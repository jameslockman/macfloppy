import Foundation

extension HFSEntry {
    var isFinderDesktop: Bool {
        guard !isDirectory, fileTypeName == "FNDR", creatorName == "ERIK",
              let nameBytes = name.data(using: .macOSRoman) else { return false }
        return HFSName.sortKey(nameBytes) == HFSName.sortKey(Data("DeskTop".utf8))
    }

    var isMFSFinderDesktop: Bool { isFinderDesktop }
}

struct MFSFinderFolders {
    static let folderBase: UInt32 = 0x10000
    let entries: [HFSEntry]
    let folderIDs: Set<UInt16>

    static func record(kind: UInt16, parent: UInt16, vertical: UInt16, horizontal: UInt16,
                       rect: [UInt16], name: Data, timestamp: UInt32) -> Data {
        var row = Data(repeating: 0, count: 95 + name.count)
        row.put16(kind, at: 0)
        row.put16(vertical, at: 2)
        row.put16(horizontal, at: 4)
        row.put16(kind == 8 ? 0x0083 : 0x0081, at: 8)
        row.put16(0x0100, at: 10)
        row.put16(parent, at: 12)
        row.put32(timestamp, at: 26)
        row.put32(timestamp, at: 30)
        row.put16(0xffff, at: 34)
        row.put16(0x003e, at: 36)
        for index in 0..<4 { row.put16(rect[index], at: 44 + 2 * index) }
        row.put16(0xfff8, at: 52)
        row.put16(0xfff0, at: 54)
        row[94] = UInt8(name.count)
        row.replaceSubrange(95..<row.count, with: name)
        return row
    }

    init(resourceData: Data) throws {
        let fork = try ClassicResourceFork(data: resourceData)
        let type: UInt32 = 0x464f424a
        var records: [(id: UInt16, parent: UInt16, name: String, created: Date, modified: Date)] = []
        for resourceID in fork.ids(type: type) where resourceID != 0 {
            guard let data = fork.resource(type: type, id: resourceID) else {
                throw HFSError.invalid("missing Finder folder resource")
            }

            let r = Binary(bytes: data)
            guard data.count >= 58, try r.u16(0) == 8 else {
                throw HFSError.invalid("unsupported Finder folder resource \(resourceID)")
            }
            let nameBytes: Data
            if let offset = [94, 98].first(where: { $0 < data.count && $0 + 1 + Int(data[$0]) == data.count }) {
                nameBytes = try r.data(offset + 1, Int(r.u8(offset)))
            } else if (data.count - 58) % 4 == 0, let name = fork.name(type: type, id: resourceID) {
                nameBytes = name
            } else {
                throw HFSError.invalid("unsupported Finder folder name layout for resource \(resourceID)")
            }
            guard !nameBytes.isEmpty, !nameBytes.contains(0), !nameBytes.contains(58),
                  let name = String(data: nameBytes, encoding: .macOSRoman) else {
                throw HFSError.invalid("invalid Finder folder name")
            }
            let id = UInt16(bitPattern: resourceID)
            let parent = try r.u16(12)
            records.append((id, parent, name,
                            Date(timeIntervalSince1970: Double(try r.u32(26)) - 2_082_844_800),
                            Date(timeIntervalSince1970: Double(try r.u32(30)) - 2_082_844_800)))
        }
        let ids = Set(records.map(\.id))
        let parents = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0.parent) })
        for record in records {
            var ancestor = record.parent
            var visited: Set<UInt16> = [record.id]
            while ancestor != 0 {
                guard visited.insert(ancestor).inserted, let next = parents[ancestor] else {
                    throw HFSError.invalid("missing or cyclic Finder folder parent")
                }
                ancestor = next
            }
        }
        folderIDs = ids
        entries = records.map {
            HFSEntry(id: Self.folderBase + UInt32($0.id),
                     parentID: $0.parent == 0 ? 2 : Self.folderBase + UInt32($0.parent),
                     name: $0.name, isDirectory: true, isLocked: false,
                     dataSize: 0, resourceSize: 0, finderInfo: Data(repeating: 0, count: 32),
                     createdAt: $0.created, modifiedAt: $0.modified, dataExtents: [], resourceExtents: [],
                     dataAllocatedSize: 0, resourceAllocatedSize: 0, catalogOffset: -1)
        }
    }
}

extension HFSVolume {
    func renamingMFSVolume(_ name: HFSName, modifiedAt: Date) throws -> Data {
        var current = self
        if let desktop = entries.first(where: \.isMFSFinderDesktop) {
            let fork = try ClassicResourceFork(data: data(for: desktop, fork: .resource))
            if var record = fork.resource(type: 0x464f424a, id: 0) {
                guard !desktop.isLocked else { throw HFSError.unsupported("Finder's DeskTop file is locked") }
                if let offset = [94, 98].first(where: { $0 < record.count && $0 + 1 + Int(record[$0]) == record.count }) {
                    record.replaceSubrange(offset..<record.count, with: Data([UInt8(name.bytes.count)]) + name.bytes)
                } else if record.count < 58 || (record.count - 58) % 4 != 0 ||
                            fork.name(type: 0x464f424a, id: 0) == nil {
                    throw HFSError.unsupported("unsupported Finder disk record")
                }
                let resource = try fork.addingResource(type: 0x464f424a, id: 0,
                                                        name: name.bytes, payload: record, replacing: true)
                current = try HFSVolume(data: replacingMFSFork(id: desktop.id, fork: .resource, with: resource,
                                                               modifiedAt: modifiedAt, allowDesktop: true))
            }
        }
        var image = current.sectorData
        image.replaceSubrange(1060..<1088, with: Data(repeating: 0, count: 28))
        image[1060] = UInt8(name.bytes.count)
        image.replaceSubrange(1061..<(1061 + name.bytes.count), with: name.bytes)
        return try current.container.replacingSectors(with: image)
    }

    func availableMFSFolderPosition(parentID: UInt32, fork: ClassicResourceFork,
                                    excluding: UInt32? = nil) throws -> (UInt16, UInt16) {
        var occupied: [(Int, Int)] = []
        for item in entries where item.parentID == parentID && item.id != excluding {
            let r: Binary
            if item.isDirectory {
                let id = Int16(bitPattern: UInt16(item.id - MFSFinderFolders.folderBase))
                guard let resource = fork.resource(type: 0x464f424a, id: id) else {
                    throw HFSError.invalid("missing folder resource")
                }
                r = Binary(bytes: resource)
                occupied.append((Int(Int16(bitPattern: try r.u16(2))), Int(Int16(bitPattern: try r.u16(4)))))
            } else {
                r = Binary(bytes: item.finderInfo)
                if try r.u16(8) & 0x0100 != 0 {
                    occupied.append((Int(Int16(bitPattern: try r.u16(10))), Int(Int16(bitPattern: try r.u16(12)))))
                }
            }
        }
        guard let position = (0..<3000).map({ ($0 / 6 * 64, $0 % 6 * 64) }).first(where: { v, h in
            !occupied.contains { abs($0.0 - v) < 32 && abs($0.1 - h) < 32 }
        }) else { throw HFSError.unsupported("no available Finder folder position") }
        return (UInt16(position.0), UInt16(position.1))
    }

    func addingMFSFolder(name: String, to parentID: UInt32, modifiedAt: Date,
                         createdAt: Date? = nil, folderModifiedAt: Date? = nil) throws -> Data {
        guard supportsMFSForkReplacement, try Binary(bytes: sectorData).u16(1034) & 0x8080 == 0 else {
            throw HFSError.unsupported("MFS folder creation requires an unlocked, untagged image")
        }
        let parent = try entry(id: parentID)
        guard parent.isDirectory else { throw HFSError.unsupported("parent must be a folder") }
        let name = try HFSName(name)
        for sibling in entries where sibling.parentID == parentID {
            guard let siblingName = sibling.name.data(using: .macOSRoman),
                  HFSName.sortKey(siblingName) != name.sortKey else {
                throw HFSError.unsupported("an item with that name already exists")
            }
        }
        let timestamp = try insertionTimestamp(modifiedAt)
        let created = try insertionTimestamp(createdAt ?? modifiedAt)
        let folderModified = try insertionTimestamp(folderModifiedAt ?? modifiedAt)
        let fobj: UInt32 = 0x464f424a
        let str: UInt32 = 0x53545220
        var current = self
        var desktop = entries.first(where: \.isMFSFinderDesktop)
        if desktop == nil {
            var info = Data(repeating: 0, count: 32)
            info.replaceSubrange(0..<8, with: Data("FNDRERIK".utf8))
            info.put16(0x4000, at: 8)
            let empty = try ClassicResourceFork.empty()
            let data = try empty.addingResource(type: str, id: 0, name: nil, payload: Data([10]) + Data("Finder 1.0".utf8))
            let staged = try addingMFSFiles([HFSFileToImport(name: "DeskTop", dataFork: Data(),
                                                             resourceFork: data, finderInfo: info,
                                                             createdAt: modifiedAt, modifiedAt: modifiedAt)], directoryID: 2)
            current = try HFSVolume(data: staged)
            desktop = current.entries.first(where: \.isMFSFinderDesktop)
        }
        guard let desktop, !desktop.isLocked else {
            throw HFSError.unsupported("Finder's DeskTop file is missing or locked")
        }
        var resource = try current.data(for: desktop, fork: .resource)
        var fork = try ClassicResourceFork(data: resource)
        if fork.resource(type: str, id: 0) == nil {
            resource = try fork.addingResource(type: str, id: 0, name: nil, payload: Data([10]) + Data("Finder 1.0".utf8))
            fork = try ClassicResourceFork(data: resource)
        }
        if fork.resource(type: fobj, id: 0) == nil {
            let diskName = try HFSName(volumeName)
            let disk = MFSFinderFolders.record(kind: 4, parent: 0xfffe, vertical: 28, horizontal: 456,
                                               rect: [62, 14, 250, 418], name: diskName.bytes, timestamp: timestamp)
            resource = try fork.addingResource(type: fobj, id: 0, name: diskName.bytes, payload: disk)
            fork = try ClassicResourceFork(data: resource)
        }
        var used = Set(fork.ids(type: fobj).map { UInt16(bitPattern: $0) })
        for file in current.entries where !file.isDirectory {
            used.insert(try Binary(bytes: file.finderInfo).u16(14))
        }
        guard let id = (1...32767).map(UInt16.init).first(where: { !used.contains($0) }) else {
            throw HFSError.unsupported("no free Finder folder ID")
        }
        let parentFolder = parentID == 2 ? UInt16(0) : UInt16(parentID - MFSFinderFolders.folderBase)
        let position = try current.availableMFSFolderPosition(parentID: parentID, fork: fork)
        let folder = MFSFinderFolders.record(kind: 8, parent: parentFolder, vertical: position.0,
                                             horizontal: position.1, rect: [82, 24, 270, 428],
                                             name: name.bytes, timestamp: timestamp)
        var datedFolder = folder
        datedFolder.put32(created, at: 26)
        datedFolder.put32(folderModified, at: 30)
        resource = try fork.addingResource(type: fobj, id: Int16(id), name: name.bytes, payload: datedFolder)
        let result = try current.replacingMFSFork(id: desktop.id, fork: .resource, with: resource,
                                                  modifiedAt: modifiedAt, allowDesktop: true)
        let checked = try HFSVolume(data: result)
        let added = try checked.entry(id: MFSFinderFolders.folderBase + UInt32(id))
        guard added.isDirectory, added.name == name.value, added.parentID == parentID else {
            throw HFSError.invalid("MFS folder creation verification failed")
        }
        return try checked.updatingMFSFinderCount(parentID: parentID, modifiedAt: modifiedAt) ?? result
    }

    func updatingMFSFinderCount(parentID: UInt32, modifiedAt: Date) throws -> Data? {
        guard let desktop = entries.first(where: \.isMFSFinderDesktop) else { return nil }
        let type: UInt32 = 0x464f424a
        let id = parentID == 2 ? Int16(0) : Int16(bitPattern: UInt16(parentID - MFSFinderFolders.folderBase))
        let fork = try ClassicResourceFork(data: data(for: desktop, fork: .resource))
        guard var record = fork.resource(type: type, id: id),
              [94, 98].contains(where: { $0 < record.count && $0 + 1 + Int(record[$0]) == record.count }) else {
            return nil
        }
        let count = try entries.filter { item in
            guard item.parentID == parentID else { return false }
            if item.isDirectory { return true }
            return try Binary(bytes: item.finderInfo).u16(8) & 0x4000 == 0
        }.count
        guard count <= Int(UInt16.max) else { throw HFSError.unsupported("Finder folder has too many items") }
        if try Binary(bytes: record).u16(60) == count { return nil }
        record.put16(UInt16(count), at: 60)
        let resource = try fork.replacingResource(type: type, id: id, payload: record)
        return try replacingMFSFork(id: desktop.id, fork: .resource, with: resource,
                                    modifiedAt: modifiedAt, allowDesktop: true)
    }
}
