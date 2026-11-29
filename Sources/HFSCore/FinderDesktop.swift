import Foundation

private struct FinderApplicationRecord {
    let creator: UInt32
    let parent: UInt32
    let name: Data
    let range: Range<Int>

    static func parse(_ data: Data) throws -> [FinderApplicationRecord] {
        let reader = Binary(bytes: data)
        var records: [FinderApplicationRecord] = []
        var cursor = 0
        while cursor < data.count {
            _ = try reader.range(cursor, 9)
            let length = Int(try reader.u8(cursor + 8))
            guard length > 0, length <= 63 else {
                throw HFSError.invalid("unsupported Finder application record name")
            }
            let end = (cursor + 9 + length + 1) & ~1
            _ = try reader.range(cursor, end - cursor)
            records.append(try FinderApplicationRecord(creator: reader.u32(cursor), parent: reader.u32(cursor + 4),
                                                       name: reader.data(cursor + 9, length), range: cursor..<end))
            cursor = end
        }
        return records
    }

    func matches(_ item: HFSEntry, name: HFSName) -> Bool {
        creator == item.creatorCode && parent == item.parentID && self.name == name.bytes
    }
}

extension HFSVolume {
    func rebuildingApplicationLocations(in fork: ClassicResourceFork) throws -> Data? {
        let type: UInt32 = 0x4150504c
        let applications = fork.resource(type: type, id: 0)
        let records = try applications.map(FinderApplicationRecord.parse) ?? []
        let items = entries.filter { !$0.isDirectory && $0.fileTypeCode == type }
        func location(_ item: HFSEntry) throws -> (parent: UInt32, name: Data) {
            guard let name = item.name.data(using: .macOSRoman), !name.isEmpty,
                  name.count <= (fileSystem == .mfs ? 63 : 31) else {
                throw HFSError.invalid("unsupported Finder application name")
            }
            return (fileSystem == .mfs ? 0 : item.parentID, name)
        }
        var creators = Set<UInt32>()
        for item in items {
            guard creators.insert(item.creatorCode).inserted else {
                throw HFSError.unsupported("multiple applications have the same creator")
            }
        }
        var retained = Data()
        var found = Set<UInt32>()
        for record in records {
            guard let item = items.first(where: { $0.creatorCode == record.creator }) else { continue }
            let expected = try location(item)
            guard record.parent == expected.parent && record.name == expected.name else { continue }
            guard found.insert(item.creatorCode).inserted else {
                throw HFSError.unsupported("ambiguous Finder application records")
            }
            if let applications { retained.append(applications.subdata(in: record.range)) }
        }
        var added = Data()
        for item in items where !found.contains(item.creatorCode) {
            let location = try location(item)
            var record = Data(repeating: 0, count: (9 + location.name.count + 1) & ~1)
            record.put32(item.creatorCode, at: 0)
            record.put32(location.parent, at: 4)
            record[8] = UInt8(location.name.count)
            record.replaceSubrange(9..<(9 + location.name.count), with: location.name)
            added.append(record)
        }
        let updated = added + retained
        if applications == updated || (applications == nil && updated.isEmpty) { return nil }
        if let applications {
            return try updated.count == applications.count
                ? fork.replacingResource(type: type, id: 0, payload: updated)
                : fork.addingResource(type: type, id: 0, name: fork.name(type: type, id: 0),
                                      payload: updated, replacing: true)
        }
        return try fork.addingResource(type: type, id: 0, name: nil, payload: updated, attributes: 0x04)
    }

    func addingHFSApplicationLocations(_ items: [HFSEntry], modifiedAt: Date) throws -> Data? {
        let added = items.filter { !$0.isDirectory && $0.fileTypeCode == 0x4150504c }
        guard !added.isEmpty,
              let desktop = entries.first(where: { $0.parentID == 2 && $0.isFinderDesktop }) else {
            return nil
        }
        let type: UInt32 = 0x4150504c
        let fork = try ClassicResourceFork(data: data(for: desktop, fork: .resource))
        let applications = fork.resource(type: type, id: 0)
        let records = try applications.map(FinderApplicationRecord.parse) ?? []
        var newRecords = Data()
        var creators = Set<UInt32>()
        let addedIDs = Set(added.map(\.id))
        for item in added {
            guard creators.insert(item.creatorCode).inserted else {
                throw HFSError.unsupported("multiple added applications have the same creator")
            }
            guard !entries.contains(where: {
                !$0.isDirectory && $0.fileTypeCode == type && $0.creatorCode == item.creatorCode &&
                    !addedIDs.contains($0.id)
            }) else {
                throw HFSError.unsupported("another application uses the same creator")
            }
            let name = try HFSName(item.name)
            let matches = records.filter { $0.creator == item.creatorCode }
            if matches.count == 1, matches[0].matches(item, name: name) { continue }
            guard matches.isEmpty else {
                throw HFSError.unsupported("another Finder application record uses the same creator")
            }
            var record = Data(repeating: 0, count: (9 + name.bytes.count + 1) & ~1)
            record.put32(item.creatorCode, at: 0)
            record.put32(item.parentID, at: 4)
            record[8] = UInt8(name.bytes.count)
            record.replaceSubrange(9..<(9 + name.bytes.count), with: name.bytes)
            newRecords.append(record)
        }
        guard !newRecords.isEmpty else { return nil }
        guard !desktop.isLocked else { throw HFSError.unsupported("Finder's Desktop file is locked") }
        if let applications {
            return try replacingHFSApplications(newRecords + applications, original: applications, fork: fork,
                                                 desktop: desktop, modifiedAt: modifiedAt)
        }
        let resources = try fork.addingResource(type: type, id: 0, name: nil, payload: newRecords, attributes: 0x04)
        return try resizingHFSResourceFork(id: desktop.id, with: resources, modifiedAt: modifiedAt)
    }

    func updatingHFSApplicationLocation(_ item: HFSEntry, name: HFSName,
                                        parentID: UInt32, modifiedAt: Date) throws -> Data? {
        guard !item.isDirectory, item.fileTypeCode == 0x4150504c,
              let desktop = entries.first(where: { $0.parentID == 2 && $0.isFinderDesktop }) else {
            return nil
        }
        let fork = try ClassicResourceFork(data: data(for: desktop, fork: .resource))
        let type: UInt32 = 0x4150504c
        guard let applications = fork.resource(type: type, id: 0) else { return nil }
        let oldName = try HFSName(item.name)
        let records = try FinderApplicationRecord.parse(applications)
        let matches = records.filter { $0.matches(item, name: oldName) }
        guard matches.count <= 1 else {
            throw HFSError.unsupported("ambiguous Finder application records")
        }
        guard let match = matches.first else { return nil }
        guard records.filter({ $0.creator == item.creatorCode && $0.parent == parentID &&
                               HFSName.sortKey($0.name) == name.sortKey }).allSatisfy({ $0.range == match.range }) else {
            throw HFSError.unsupported("the new application location conflicts with the Finder desktop")
        }
        guard !desktop.isLocked else { throw HFSError.unsupported("Finder's Desktop file is locked") }
        var record = Data(repeating: 0, count: (9 + name.bytes.count + 1) & ~1)
        record.put32(item.creatorCode, at: 0)
        record.put32(parentID, at: 4)
        record[8] = UInt8(name.bytes.count)
        record.replaceSubrange(9..<(9 + name.bytes.count), with: name.bytes)
        var updated = applications
        updated.replaceSubrange(match.range, with: record)
        return try replacingHFSApplications(updated, original: applications, fork: fork,
                                             desktop: desktop, modifiedAt: modifiedAt)
    }

    func removingHFSApplicationLocations(_ items: [HFSEntry], modifiedAt: Date) throws -> Data? {
        let applicationsToRemove = items.filter { !$0.isDirectory && $0.fileTypeCode == 0x4150504c }
        guard !applicationsToRemove.isEmpty,
              let desktop = entries.first(where: { $0.parentID == 2 && $0.isFinderDesktop }) else {
            return nil
        }
        let type: UInt32 = 0x4150504c
        let fork = try ClassicResourceFork(data: data(for: desktop, fork: .resource))
        guard let applications = fork.resource(type: type, id: 0) else { return nil }
        let records = try FinderApplicationRecord.parse(applications)
        var removed: Set<Int> = []
        for item in applicationsToRemove {
            let name = try HFSName(item.name)
            let matches = records.enumerated().filter { $0.element.matches(item, name: name) }
            guard matches.count <= 1 else { throw HFSError.unsupported("ambiguous Finder application records") }
            if let match = matches.first { removed.insert(match.offset) }
        }
        guard !removed.isEmpty else { return nil }
        guard !desktop.isLocked else { throw HFSError.unsupported("Finder's Desktop file is locked") }
        var updated = Data()
        for (index, record) in records.enumerated() where !removed.contains(index) {
            updated.append(applications.subdata(in: record.range))
        }
        return try replacingHFSApplications(updated, original: applications, fork: fork,
                                             desktop: desktop, modifiedAt: modifiedAt)
    }

    private func replacingHFSApplications(_ updated: Data, original: Data, fork: ClassicResourceFork,
                                          desktop: HFSEntry, modifiedAt: Date) throws -> Data {
        let type: UInt32 = 0x4150504c
        let resources = try updated.count == original.count
            ? fork.replacingResource(type: type, id: 0, payload: updated)
            : fork.addingResource(type: type, id: 0, name: fork.name(type: type, id: 0),
                                  payload: updated, replacing: true)
        return try resizingHFSResourceFork(id: desktop.id, with: resources, modifiedAt: modifiedAt)
    }
}
