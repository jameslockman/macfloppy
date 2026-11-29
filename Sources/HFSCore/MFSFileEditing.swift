import Foundation

private func mfsCommentID(_ name: Data) -> Int16 {
    var hash: UInt16 = 0
    for byte in name {
        hash ^= UInt16(byte)
        hash = (hash >> 1) | (hash << 15)
        if hash & 0x8000 == 0 { hash = 0 &- hash }
    }
    return Int16(bitPattern: hash)
}

extension HFSVolume {
    func changingMFSItem(id: UInt32, name: String?, parentID: UInt32?, modifiedAt: Date) throws -> Data {
        guard supportsMFSForkReplacement, try Binary(bytes: sectorData).u16(1034) & 0x8080 == 0 else {
            throw HFSError.unsupported("MFS edits require an unlocked, untagged image")
        }
        let item = try entry(id: id)
        guard id != 2, !item.isLocked,
              !item.isMFSFinderDesktop else {
            throw HFSError.unsupported("disk root, locked files and Finder's DeskTop cannot be changed")
        }
        let destination = try entry(id: parentID ?? item.parentID)
        guard destination.isDirectory else { throw HFSError.unsupported("destination must be a folder") }
        var ancestor = destination.id
        while ancestor != 2 {
            guard ancestor != id else { throw HFSError.unsupported("a folder cannot be moved into itself") }
            ancestor = try entry(id: ancestor).parentID
        }
        let newName = (name ?? item.name).precomposedStringWithCanonicalMapping
        guard !newName.isEmpty, !newName.contains(":"), !newName.contains("\0"),
              let bytes = newName.data(using: .macOSRoman), bytes.count <= (item.isDirectory ? 31 : 63) else {
            throw HFSError.unsupported("invalid MFS item name")
        }
        for other in entries where other.id != id && other.id != 2 &&
            (other.parentID == destination.id || (!item.isDirectory && !other.isDirectory)) {
            guard let otherName = other.name.data(using: .macOSRoman),
                  HFSName.sortKey(otherName) != HFSName.sortKey(bytes) else {
                throw HFSError.unsupported("an item with that name already exists")
            }
        }
        if item.name == newName && item.parentID == destination.id {
            return try container.replacingSectors(with: sectorData)
        }
        let commentType: UInt32 = 0x46434d54
        var commentIDs: (old: Int16, new: Int16)?
        if item.name != newName, let desktop = entries.first(where: \.isMFSFinderDesktop) {
            guard let oldName = item.name.data(using: .macOSRoman) else {
                throw HFSError.invalid("invalid MFS item name")
            }
            let oldID = mfsCommentID(oldName)
            let newID = mfsCommentID(bytes)
            let fork = try ClassicResourceFork(data: data(for: desktop, fork: .resource))
            if oldID != newID, fork.resource(type: commentType, id: oldID) != nil {
                guard !desktop.isLocked else { throw HFSError.unsupported("Finder's DeskTop file is locked") }
                guard fork.resource(type: commentType, id: newID) == nil else {
                    throw HFSError.unsupported("the new name conflicts with an existing Finder comment")
                }
                for other in entries where other.id != id && other.id != 2 && !other.isMFSFinderDesktop {
                    guard let otherName = other.name.data(using: .macOSRoman) else {
                        throw HFSError.invalid("invalid MFS item name")
                    }
                    let otherID = mfsCommentID(otherName)
                    guard otherID != oldID && otherID != newID else {
                        throw HFSError.unsupported("Finder comments cannot be preserved because item names collide")
                    }
                }
                commentIDs = (oldID, newID)
            } else if oldID != newID, fork.resource(type: commentType, id: newID) != nil {
                throw HFSError.unsupported("the new name conflicts with an existing Finder comment")
            }
        }
        let folderID = destination.id == 2 ? UInt16(0) : UInt16(destination.id - MFSFinderFolders.folderBase)
        var result: Data
        if item.isDirectory {
            guard let desktop = entries.first(where: \.isMFSFinderDesktop), !desktop.isLocked else {
                throw HFSError.unsupported("Finder's DeskTop file is missing or locked")
            }
            let fork = try ClassicResourceFork(data: data(for: desktop, fork: .resource))
            let resourceID = Int16(bitPattern: UInt16(id - MFSFinderFolders.folderBase))
            guard var record = fork.resource(type: 0x464f424a, id: resourceID) else {
                throw HFSError.invalid("missing Finder folder resource")
            }
            record.put16(folderID, at: 12)
            if item.parentID != destination.id {
                let position = try availableMFSFolderPosition(parentID: destination.id, fork: fork, excluding: id)
                record.put16(position.0, at: 2)
                record.put16(position.1, at: 4)
            }
            if let offset = [94, 98].first(where: { $0 < record.count && $0 + 1 + Int(record[$0]) == record.count }) {
                record.replaceSubrange(offset..<record.count, with: Data([UInt8(bytes.count)]) + bytes)
            }
            let resource = try fork.addingResource(type: 0x464f424a, id: resourceID,
                                                   name: bytes, payload: record, replacing: true)
            result = try replacingMFSFork(id: desktop.id, fork: .resource, with: resource,
                                           modifiedAt: modifiedAt, allowDesktop: true)
        } else {
            let reader = Binary(bytes: sectorData)
            let start = Int(try reader.u16(1038)) * 512
            let end = start + Int(try reader.u16(1040)) * 512
            var rows: [Data] = []
            for sector in stride(from: start, to: end, by: 512) {
                var offset = sector
                while offset < sector + 512 && sectorData[offset] & 0x80 != 0 {
                    let length = (51 + Int(sectorData[offset + 50]) + 1) & ~1
                    var row = sectorData.subdata(in: offset..<(offset + length))
                    if offset == item.catalogOffset {
                        row = row.subdata(in: 0..<51)
                        row[50] = UInt8(bytes.count)
                        row.append(bytes)
                        if row.count % 2 != 0 { row.append(0) }
                        row.put16(folderID, at: 16)
                        if item.parentID != destination.id {
                            row.put16(try Binary(bytes: row).u16(10) & ~0x0100, at: 10)
                        }
                    }
                    rows.append(row)
                    offset += length
                }
            }
            var image = sectorData
            image.replaceSubrange(start..<end, with: Data(repeating: 0, count: end - start))
            var offset = start
            for row in rows {
                if offset % 512 + row.count > 512 { offset = (offset / 512 + 1) * 512 }
                guard offset + row.count <= end else { throw HFSError.unsupported("MFS directory is full") }
                image.replaceSubrange(offset..<(offset + row.count), with: row)
                offset += row.count
            }
            result = try container.replacingSectors(with: image)
            let checked = try HFSVolume(data: result)
            let output = Binary(bytes: checked.sectorData)
            let originals = try Dictionary(uniqueKeysWithValues: entries.filter { !$0.isDirectory }.map {
                (try reader.u32($0.catalogOffset + 18), $0)
            })
            for copy in checked.entries where !copy.isDirectory {
                let number = try output.u32(copy.catalogOffset + 18)
                guard let original = originals[number],
                      try checked.data(for: copy) == data(for: original),
                      try checked.data(for: copy, fork: .resource) == data(for: original, fork: .resource),
                      original.id == id || (copy.name == original.name && copy.finderInfo == original.finderInfo &&
                                             copy.parentID == original.parentID) else {
                    throw HFSError.invalid("MFS item edit changed another file")
                }
            }
        }
        var checked = try HFSVolume(data: result)
        guard let changed = checked.entries.first(where: {
            $0.isDirectory == item.isDirectory && $0.name == newName && $0.parentID == destination.id
        }) else { throw HFSError.invalid("MFS item edit verification failed") }
        if !item.isDirectory {
            guard try checked.data(for: changed) == data(for: item),
                  try checked.data(for: changed, fork: .resource) == data(for: item, fork: .resource) else {
                throw HFSError.invalid("MFS item edit changed file forks")
            }
        }
        if item.parentID != destination.id {
            for parent in Set([item.parentID, destination.id]).sorted() {
                if let updated = try checked.updatingMFSFinderCount(parentID: parent, modifiedAt: modifiedAt) {
                    result = updated
                    checked = try HFSVolume(data: updated)
                }
            }
        }
        if let commentIDs {
            guard let desktop = checked.entries.first(where: \.isMFSFinderDesktop) else {
                throw HFSError.invalid("Finder's DeskTop file is missing")
            }
            let fork = try ClassicResourceFork(data: checked.data(for: desktop, fork: .resource))
            let resource = try fork.changingResourceID(type: commentType, from: commentIDs.old, to: commentIDs.new)
            result = try checked.replacingMFSFork(id: desktop.id, fork: .resource, with: resource,
                                                  modifiedAt: modifiedAt, allowDesktop: true)
        }
        return result
    }

    func deletingMFSFiles(ids: [UInt32]) throws -> Data {
        guard supportsMFSForkReplacement, try Binary(bytes: sectorData).u16(1034) & 0x8080 == 0 else {
            throw HFSError.unsupported("MFS edits require an unlocked, untagged image")
        }
        guard !ids.isEmpty, Set(ids).count == ids.count else {
            throw HFSError.invalid("choose distinct MFS files to delete")
        }
        let removed = try ids.map { try entry(id: $0) }
        guard removed.allSatisfy({ !$0.isDirectory && !$0.isLocked && !$0.isMFSFinderDesktop }) else {
            throw HFSError.unsupported("locked files, folders, and Finder's DeskTop metadata cannot be deleted")
        }
        let reader = Binary(bytes: sectorData)
        var image = sectorData
        let removedOffsets = Set(removed.map(\.catalogOffset))
        var freed = 0
        for item in removed {
            for block in (item.dataExtents + item.resourceExtents).flatMap({ Array($0.start..<($0.start + $0.count)) }) {
                let offset = 1088 + block * 3 / 2
                if block % 2 == 0 {
                    image[offset] = 0
                    image[offset + 1] &= 0x0f
                } else {
                    image[offset] &= 0xf0
                    image[offset + 1] = 0
                }
                freed += 1
            }
        }
        let start = Int(try reader.u16(1038)) * 512
        let end = start + Int(try reader.u16(1040)) * 512
        for sector in stride(from: start, to: end, by: 512) {
            var source = sector
            var destination = sector
            while source < sector + 512 && sectorData[source] & 0x80 != 0 {
                let length = (51 + Int(sectorData[source + 50]) + 1) & ~1
                if !removedOffsets.contains(source) {
                    image.replaceSubrange(destination..<(destination + length),
                                          with: sectorData[source..<(source + length)])
                    destination += length
                }
                source += length
            }
            if destination < source { image[destination] = 0 }
        }
        image.put16(UInt16(entries.filter { !$0.isDirectory }.count - removed.count), at: 1036)
        image.put16(UInt16(freeAllocationBlocks + freed), at: 1058)
        let result = try container.replacingSectors(with: image)
        let checked = try HFSVolume(data: result)
        let output = Binary(bytes: checked.sectorData)
        let byNumber = try Dictionary(uniqueKeysWithValues: checked.entries.filter { !$0.isDirectory }.map {
            (try output.u32($0.catalogOffset + 18), $0)
        })
        for original in entries where !original.isDirectory && !removedOffsets.contains(original.catalogOffset) {
            let number = try reader.u32(original.catalogOffset + 18)
            guard let copy = byNumber[number], copy.name == original.name, copy.finderInfo == original.finderInfo,
                  try checked.data(for: copy) == data(for: original),
                  try checked.data(for: copy, fork: .resource) == data(for: original, fork: .resource) else {
                throw HFSError.invalid("MFS deletion changed surviving file data or metadata")
            }
        }
        var updated = checked
        var outputData = result
        for parentID in Set(removed.map(\.parentID)).sorted() {
            if let data = try updated.updatingMFSFinderCount(parentID: parentID, modifiedAt: Date()) {
                outputData = data
                updated = try HFSVolume(data: data)
            }
        }
        return outputData
    }

    func addingMFSFiles(_ files: [HFSFileToImport], directoryID: UInt32) throws -> Data {
        guard supportsMFSForkReplacement, try Binary(bytes: sectorData).u16(1034) & 0x8080 == 0 else {
            throw HFSError.unsupported("MFS edits require an unlocked, untagged image")
        }
        guard !files.isEmpty, try entry(id: directoryID).isDirectory else {
            throw HFSError.unsupported("MFS imports require files and a valid destination folder")
        }
        let folderID = directoryID == 2 ? UInt16(0) : UInt16(directoryID - MFSFinderFolders.folderBase)
        let reader = Binary(bytes: sectorData)
        var image = sectorData
        let directoryStart = Int(try reader.u16(1038)) * 512
        let directoryEnd = directoryStart + Int(try reader.u16(1040)) * 512
        var next = try reader.u32(1054)
        let fileNumbers = try entries.filter { !$0.isDirectory }.map { try reader.u32($0.catalogOffset + 18) }
        guard next > (fileNumbers.max() ?? 0), UInt64(next) + UInt64(files.count) <= UInt64(UInt32.max),
              entries.filter({ !$0.isDirectory }).count + files.count <= Int(UInt16.max) else {
            throw HFSError.invalid("invalid MFS next file number or file count")
        }
        var names = Set(try entries.filter { !$0.isDirectory }.map { entry -> [UInt32] in
            guard let bytes = entry.name.data(using: .macOSRoman) else { throw HFSError.invalid("invalid MFS name") }
            return HFSName.sortKey(bytes)
        })
        var free = freeAllocationBlocks
        func link(_ block: Int) -> Int {
            let offset = 1088 + block * 3 / 2
            let word = Int(image[offset]) << 8 | Int(image[offset + 1])
            return block % 2 == 0 ? word >> 4 : word & 0xfff
        }
        func setLink(_ block: Int, _ value: Int) {
            let offset = 1088 + block * 3 / 2
            if block % 2 == 0 {
                image[offset] = UInt8(value >> 4)
                image[offset + 1] = (image[offset + 1] & 15) | UInt8((value & 15) << 4)
            } else {
                image[offset] = (image[offset] & 0xf0) | UInt8(value >> 8)
                image[offset + 1] = UInt8(value & 255)
            }
        }
        func allocate(_ data: Data) throws -> (UInt16, UInt32) {
            guard data.count <= image.count else { throw HFSError.unsupported("file fork exceeds MFS image capacity") }
            let count = (data.count + allocationBlockSize - 1) / allocationBlockSize
            guard count <= free else { throw HFSError.unsupported("MFS image is full") }
            let blocks = Array((0..<totalAllocationBlocks).filter { link($0) == 0 }.prefix(count))
            guard blocks.count == count else { throw HFSError.invalid("MFS free-block count disagrees with map") }
            for (index, block) in blocks.enumerated() {
                setLink(block, index + 1 == blocks.count ? 1 : blocks[index + 1] + 2)
                let offset = allocationStart + block * allocationBlockSize
                let from = index * allocationBlockSize
                let length = min(allocationBlockSize, data.count - from)
                image.replaceSubrange(offset..<(offset + length), with: data[from..<(from + length)])
            }
            free -= count
            return (UInt16(blocks.first.map { $0 + 2 } ?? 0), UInt32(count * allocationBlockSize))
        }
        for file in files {
            let normalized = file.name.precomposedStringWithCanonicalMapping
            guard !normalized.isEmpty, !normalized.contains(":"), !normalized.contains("\0"),
                  let name = normalized.data(using: .macOSRoman), name.count <= 63,
                  names.insert(HFSName.sortKey(name)).inserted else {
                throw HFSError.unsupported("invalid or duplicate MFS filename: \(file.name)")
            }
            guard file.finderInfo.count == 32, file.finderInfo.suffix(16).allSatisfy({ $0 == 0 }) else {
                throw HFSError.unsupported("MFS cannot preserve extended Finder metadata for \(file.name)")
            }
            let length = (51 + name.count + 1) & ~1
            var destination: Int?
            for sector in stride(from: directoryStart, to: directoryEnd, by: 512) {
                var offset = sector
                while offset < sector + 512 && image[offset] & 0x80 != 0 {
                    offset += (51 + Int(image[offset + 50]) + 1) & ~1
                }
                if offset + length <= sector + 512 { destination = offset; break }
            }
            guard let offset = destination else { throw HFSError.unsupported("MFS directory is full") }
            let data = try allocate(file.dataFork)
            let resource = try allocate(file.resourceFork)
            var row = Data(repeating: 0, count: length)
            row[0] = file.locked ? 0x81 : 0x80
            row.replaceSubrange(2..<18, with: file.finderInfo.prefix(16))
            // A copied file must not retain another disk's folder or initialized icon position.
            row.put16(try Binary(bytes: row).u16(10) & ~0x0100, at: 10)
            row.put16(folderID, at: 16)
            row.put32(next, at: 18)
            row.put16(data.0, at: 22)
            row.put32(UInt32(file.dataFork.count), at: 24)
            row.put32(data.1, at: 28)
            row.put16(resource.0, at: 32)
            row.put32(UInt32(file.resourceFork.count), at: 34)
            row.put32(resource.1, at: 38)
            row.put32(try insertionTimestamp(file.createdAt), at: 42)
            row.put32(try insertionTimestamp(file.modifiedAt), at: 46)
            row[50] = UInt8(name.count)
            row.replaceSubrange(51..<(51 + name.count), with: name)
            image.replaceSubrange(offset..<(offset + length), with: row)
            if (offset + length) % 512 != 0 { image[offset + length] = 0 }
            next += 1
        }
        image.put16(UInt16(entries.filter { !$0.isDirectory }.count + files.count), at: 1036)
        image.put32(next, at: 1054)
        image.put16(UInt16(free), at: 1058)
        let result = try container.replacingSectors(with: image)
        let checked = try HFSVolume(data: result)
        let output = Binary(bytes: checked.sectorData)
        let byNumber = try Dictionary(uniqueKeysWithValues: checked.entries.filter { !$0.isDirectory }.map {
            (try output.u32($0.catalogOffset + 18), $0)
        })
        for original in entries where !original.isDirectory {
            let number = try reader.u32(original.catalogOffset + 18)
            guard let copy = byNumber[number], copy.name == original.name, copy.finderInfo == original.finderInfo,
                  try checked.data(for: copy) == data(for: original),
                  try checked.data(for: copy, fork: .resource) == data(for: original, fork: .resource) else {
                throw HFSError.invalid("MFS insertion changed existing file data or metadata")
            }
        }
        for file in files {
            guard let inserted = checked.entries.first(where: { $0.name == file.name.precomposedStringWithCanonicalMapping }),
                  try checked.data(for: inserted) == file.dataFork,
                  try checked.data(for: inserted, fork: .resource) == file.resourceFork else {
                throw HFSError.invalid("MFS inserted file verification failed")
            }
        }
        return try checked.updatingMFSFinderCount(parentID: directoryID, modifiedAt: Date()) ?? result
    }
}
