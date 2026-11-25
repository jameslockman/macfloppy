import Foundation

public struct HFSFileToImport: Sendable {
    public let name: String
    public let dataFork: Data
    public let resourceFork: Data
    public let finderInfo: Data
    public let createdAt: Date
    public let modifiedAt: Date
    public let locked: Bool

    public init(name: String, dataFork: Data, resourceFork: Data = Data(),
                finderInfo: Data = Data(repeating: 0, count: 32),
                createdAt: Date = Date(), modifiedAt: Date = Date(), locked: Bool = false) {
        self.name = name
        self.dataFork = dataFork
        self.resourceFork = resourceFork
        self.finderInfo = finderInfo
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.locked = locked
    }
}

public extension HFSVolume {
    /// Adds regular files to a copy. Never replaces existing entries or changes image capacity.
    func addingFiles(_ files: [HFSFileToImport], to directoryID: UInt32 = 2,
                     modifiedAt: Date = Date()) throws -> Data {
        guard supportsForkReplacement, cleanlyUnmounted else {
            throw HFSError.unsupported("insertion requires a clean, untagged raw or Disk Copy 4.2 image")
        }
        let source = sectorData
        let reader = Binary(bytes: source)
        guard try reader.u16(1034) & 0x8080 == 0 else { throw HFSError.unsupported("volume is locked") }
        let directory = try entry(id: directoryID)
        guard directory.isDirectory, !files.isEmpty else {
            throw HFSError.invalid("choose an existing directory and at least one regular file")
        }
        try validateWriteAllocation()
        let timestamp = try insertionTimestamp(modifiedAt)
        let nextID = try reader.u32(1054)
        guard nextID >= 16, nextID > (entries.map(\.id).max() ?? 2),
              UInt64(nextID) + UInt64(files.count) <= UInt64(UInt32.max) else {
            throw HFSError.invalid("invalid or exhausted next catalog ID")
        }
        let names = try files.map { try HFSName($0.name) }
        var usedNames = Set(try entries.filter { $0.parentID == directoryID }.map {
            try HFSName($0.name).sortKey
        })
        var requiredBlocks = 0
        for (index, file) in files.enumerated() {
            guard usedNames.insert(names[index].sortKey).inserted else {
                throw HFSError.unsupported("name already exists or collides under HFS comparison: \(names[index].value)")
            }
            guard file.finderInfo.count == 32,
                  file.dataFork.count <= Self.maximumImageSize, file.resourceFork.count <= Self.maximumImageSize else {
                throw HFSError.invalid("invalid FinderInfo or oversized imported fork")
            }
            _ = try insertionTimestamp(file.createdAt)
            _ = try insertionTimestamp(file.modifiedAt)
            requiredBlocks += (file.dataFork.count + allocationBlockSize - 1) / allocationBlockSize
            requiredBlocks += (file.resourceFork.count + allocationBlockSize - 1) / allocationBlockSize
            guard requiredBlocks <= totalAllocationBlocks else {
                throw HFSError.unsupported("imported forks exceed disk capacity")
            }
        }
        let catalogData = try Self.read(source, extents: catalogExtents, size: Int(reader.u32(1170)),
                                        blockSize: allocationBlockSize, allocationStart: allocationStart)
        let oldOverflowExtents = try Self.extents(reader, at: 1158, blocks: totalAllocationBlocks)
        let overflowData = try Self.read(source, extents: oldOverflowExtents, size: Int(reader.u32(1154)),
                                         blockSize: allocationBlockSize, allocationStart: allocationStart)
        try HFSBTreeWriter.validate(catalogData, kind: .catalog)
        try HFSBTreeWriter.validate(overflowData, kind: .extents)
        var catalogRows = try BTree(data: catalogData).records.map(\.bytes)
        let existingOverflow = try BTree(data: overflowData).records.map(\.bytes).filter {
            try Binary(bytes: $0).u32(2) != 4
        }
        let childCounts = Dictionary(grouping: entries.filter { $0.id != 2 }, by: \.parentID).mapValues(\.count)
        var foundDirectory = false
        var directoryThreads = Set<UInt32>()
        var fileThreads = Set<UInt32>()
        var requiredFileThreads = Set<UInt32>()
        for index in catalogRows.indices {
            let rowReader = Binary(bytes: catalogRows[index])
            let body = (Int(try rowReader.u8(0)) + 2) & ~1
            let type = try rowReader.u8(body)
            if type == 1 {
                let id = try rowReader.u32(body + 6)
                guard try rowReader.u16(body + 4) == childCounts[id, default: 0] else {
                    throw HFSError.invalid("directory valence disagrees with catalog; writes refused")
                }
                if id == directoryID {
                    let count = childCounts[id, default: 0] + files.count
                    guard count <= Int(UInt16.max) else { throw HFSError.unsupported("directory is full") }
                    catalogRows[index].put16(UInt16(count), at: body + 4)
                    catalogRows[index].put32(timestamp, at: body + 14)
                    foundDirectory = true
                }
            } else if type == 2 {
                if try rowReader.u8(body + 2) & 2 != 0 {
                    requiredFileThreads.insert(try rowReader.u32(body + 20))
                }
            } else if type == 3 || type == 4 {
                _ = try rowReader.range(body, 46)
                let id = try rowReader.u32(2)
                let owner = try entry(id: id)
                guard try rowReader.u8(6) == 0, owner.isDirectory == (type == 3),
                      try rowReader.u32(body + 10) == owner.parentID,
                      try rowReader.name(body + 14, maximum: 31) == owner.name else {
                    throw HFSError.invalid("catalog thread disagrees with its entry")
                }
                if type == 3 { directoryThreads.insert(id) }
                else { fileThreads.insert(id) }
            }
        }
        guard directoryThreads == Set(entries.filter(\.isDirectory).map(\.id)),
              fileThreads == requiredFileThreads else {
            throw HFSError.invalid("missing or inconsistent catalog threads")
        }
        guard foundDirectory else { throw HFSError.notFound(directoryID) }
        var prepared: [Data] = []
        for (index, file) in files.enumerated() {
            prepared.append(try importRecord(file, name: names[index], id: nextID + UInt32(index),
                                             parent: directoryID, dataExtents: [], resourceExtents: []))
        }
        let catalogBytes = try HFSBTreeWriter.build(catalogRows + prepared, kind: .catalog,
                                                    template: catalogData, blockSize: allocationBlockSize).count
        var available = (0..<totalAllocationBlocks).map {
            source[bitmapStart + $0 / 8] & UInt8(0x80 >> ($0 % 8)) == 0
        }
        for extent in catalogExtents + oldOverflowExtents {
            for block in extent.start..<(extent.start + extent.count) { available[block] = true }
        }
        var reservation = try HFSBTreeWriter.build(existingOverflow, kind: .extents,
                                                   template: overflowData, blockSize: allocationBlockSize).count
        while reservation <= totalAllocationBlocks * allocationBlockSize {
            var allocator = InsertionAllocator(free: available)
            let newOverflowExtents = try allocator.take(reservation / allocationBlockSize, limit: 3)
            let newCatalogExtents = try allocator.take(catalogBytes / allocationBlockSize)
            var importedExtents: [(data: [Extent], resource: [Extent])] = []
            var newOverflowRows = existingOverflow + overflowRecords(newCatalogExtents, id: 4, resource: false)
            var newCatalogRows = catalogRows
            for (index, file) in files.enumerated() {
                let data = try allocator.take((file.dataFork.count + allocationBlockSize - 1) / allocationBlockSize)
                let resource = try allocator.take((file.resourceFork.count + allocationBlockSize - 1) / allocationBlockSize)
                let id = nextID + UInt32(index)
                importedExtents.append((data, resource))
                newCatalogRows.append(try importRecord(file, name: names[index], id: id, parent: directoryID,
                                                        dataExtents: data, resourceExtents: resource))
                newOverflowRows += overflowRecords(data, id: id, resource: false)
                newOverflowRows += overflowRecords(resource, id: id, resource: true)
            }
            let newOverflow = try HFSBTreeWriter.build(newOverflowRows, kind: .extents, template: overflowData,
                                                       blockSize: allocationBlockSize, minimumBytes: reservation)
            if newOverflow.count > reservation {
                reservation = newOverflow.count
                continue
            }
            let newCatalog = try HFSBTreeWriter.build(newCatalogRows, kind: .catalog, template: catalogData,
                                                      blockSize: allocationBlockSize)
            guard newCatalog.count == catalogBytes else { throw HFSError.invalid("catalog allocation changed unexpectedly") }
            var result = source
            store(newCatalog, in: newCatalogExtents, image: &result)
            store(newOverflow, in: newOverflowExtents, image: &result)
            for (index, file) in files.enumerated() {
                store(file.dataFork, in: importedExtents[index].data, image: &result)
                store(file.resourceFork, in: importedExtents[index].resource, image: &result)
            }
            for block in 0..<totalAllocationBlocks {
                let mask = UInt8(0x80 >> (block % 8))
                if allocator.free[block] { result[bitmapStart + block / 8] &= ~mask }
                else { result[bitmapStart + block / 8] |= mask }
            }
            let rootFiles = entries.filter { $0.parentID == 2 && !$0.isDirectory }.count
                + (directoryID == 2 ? files.count : 0)
            let rootDirectories = entries.filter { $0.parentID == 2 && $0.isDirectory }.count
            guard rootFiles <= Int(UInt16.max), rootDirectories <= Int(UInt16.max) else {
                throw HFSError.unsupported("root directory count exceeds HFS limits")
            }
            result.put16(UInt16(rootFiles), at: 1036)
            result.put16(UInt16(allocator.free.filter { $0 }.count), at: 1058)
            result.put16(0, at: 1040)
            result.put32(nextID + UInt32(files.count), at: 1054)
            result.put32(timestamp, at: 1030)
            result.put32(try reader.u32(1094) &+ 1, at: 1094)
            result.put16(UInt16(rootDirectories), at: 1106)
            result.put32(UInt32(entries.filter { !$0.isDirectory }.count + files.count), at: 1108)
            result.put32(UInt32(entries.filter { $0.isDirectory && $0.id != 2 }.count), at: 1112)
            result.put32(UInt32(newOverflow.count), at: 1154)
            putExtents(newOverflowExtents, at: 1158, in: &result)
            result.put32(UInt32(newCatalog.count), at: 1170)
            putExtents(newCatalogExtents, at: 1174, in: &result)
            if try reader.u16(source.count - 1024) == 0x4244 {
                result.replaceSubrange((result.count - 1024)..<(result.count - 512),
                                       with: result.subdata(in: 1024..<1536))
            }
            let wrapped = try container.replacingSectors(with: result)
            let checked = try HFSVolume(data: wrapped)
            try checked.validateWriteAllocation()
            guard checked.entries.count == entries.count + files.count else {
                throw HFSError.invalid("inserted catalog count differs")
            }
            for original in entries {
                let copy = try checked.entry(id: original.id)
                guard copy.name == original.name, copy.parentID == original.parentID,
                      copy.isDirectory == original.isDirectory, copy.finderInfo == original.finderInfo,
                      copy.createdAt == original.createdAt,
                      copy.modifiedAt == (original.id == directoryID
                          ? Date(timeIntervalSince1970: Double(timestamp) - 2_082_844_800) : original.modifiedAt) else {
                    throw HFSError.invalid("existing entry metadata changed during insertion")
                }
                if !original.isDirectory {
                    guard try checked.data(for: copy) == data(for: original),
                          try checked.data(for: copy, fork: .resource) == data(for: original, fork: .resource) else {
                        throw HFSError.invalid("existing file forks changed during insertion")
                    }
                }
            }
            for (index, file) in files.enumerated() {
                let entry = try checked.entry(id: nextID + UInt32(index))
                guard entry.parentID == directoryID, entry.name == names[index].value,
                      entry.finderInfo == file.finderInfo,
                      try insertionTimestamp(entry.createdAt) == insertionTimestamp(file.createdAt),
                      try insertionTimestamp(entry.modifiedAt) == insertionTimestamp(file.modifiedAt),
                      try checked.data(for: entry) == file.dataFork,
                      try checked.data(for: entry, fork: .resource) == file.resourceFork else {
                    throw HFSError.invalid("imported file verification failed")
                }
            }
            return wrapped
        }
        throw HFSError.unsupported("not enough space for HFS metadata")
    }

    private func importRecord(_ file: HFSFileToImport, name: HFSName, id: UInt32, parent: UInt32,
                              dataExtents: [Extent], resourceExtents: [Extent]) throws -> Data {
        var record = Data(repeating: 0, count: (8 + name.bytes.count) & ~1)
        record[0] = UInt8(6 + name.bytes.count)
        record.put32(parent, at: 2)
        record[6] = UInt8(name.bytes.count)
        record.replaceSubrange(7..<(7 + name.bytes.count), with: name.bytes)
        var body = Data(repeating: 0, count: 102)
        body[0] = 2
        body[2] = file.locked ? 0x81 : 0x80
        body.replaceSubrange(4..<20, with: file.finderInfo.prefix(16))
        body.replaceSubrange(56..<72, with: file.finderInfo.suffix(16))
        body.put32(id, at: 20)
        body.put32(UInt32(file.dataFork.count), at: 26)
        body.put32(UInt32((file.dataFork.count + allocationBlockSize - 1) / allocationBlockSize * allocationBlockSize), at: 30)
        body.put32(UInt32(file.resourceFork.count), at: 36)
        body.put32(UInt32((file.resourceFork.count + allocationBlockSize - 1) / allocationBlockSize * allocationBlockSize), at: 40)
        body.put32(try insertionTimestamp(file.createdAt), at: 44)
        body.put32(try insertionTimestamp(file.modifiedAt), at: 48)
        putExtents(dataExtents, at: 74, in: &body)
        putExtents(resourceExtents, at: 86, in: &body)
        return record + body
    }

    private func overflowRecords(_ extents: [Extent], id: UInt32, resource: Bool) -> [Data] {
        var start = extents.prefix(3).reduce(0) { $0 + $1.count }
        var records: [Data] = []
        for offset in stride(from: 3, to: extents.count, by: 3) {
            let group = Array(extents[offset..<min(offset + 3, extents.count)])
            var record = Data(repeating: 0, count: 20)
            record[0] = 7
            record[1] = resource ? 255 : 0
            record.put32(id, at: 2)
            record.put16(UInt16(start), at: 6)
            putExtents(group, at: 8, in: &record)
            records.append(record)
            start += group.reduce(0) { $0 + $1.count }
        }
        return records
    }

    private func putExtents(_ extents: [Extent], at offset: Int, in data: inout Data) {
        for index in 0..<3 {
            data.put16(index < extents.count ? UInt16(extents[index].start) : 0, at: offset + index * 4)
            data.put16(index < extents.count ? UInt16(extents[index].count) : 0, at: offset + index * 4 + 2)
        }
    }

    private func store(_ bytes: Data, in extents: [Extent], image: inout Data) {
        var consumed = 0
        for extent in extents {
            let start = allocationStart + extent.start * allocationBlockSize
            let capacity = extent.count * allocationBlockSize
            image.replaceSubrange(start..<(start + capacity), with: Data(repeating: 0, count: capacity))
            let count = min(capacity, bytes.count - consumed)
            image.replaceSubrange(start..<(start + count), with: bytes.subdata(in: consumed..<(consumed + count)))
            consumed += count
        }
    }
}

private func insertionTimestamp(_ date: Date) throws -> UInt32 {
    let seconds = date.timeIntervalSince1970 + 2_082_844_800
    guard seconds.isFinite, seconds >= 0, seconds <= Double(UInt32.max) else {
        throw HFSError.unsupported("date cannot be represented in classic HFS (1904-2040)")
    }
    return UInt32(seconds)
}

private struct InsertionAllocator {
    var free: [Bool]

    mutating func take(_ count: Int, limit: Int? = nil) throws -> [Extent] {
        guard count > 0 else { return [] }
        var runs: [Extent] = []
        var index = 0
        while index < free.count {
            if !free[index] { index += 1; continue }
            let start = index
            while index < free.count && free[index] { index += 1 }
            runs.append(Extent(start: start, count: index - start))
        }
        runs.sort { $0.count == $1.count ? $0.start < $1.start : $0.count > $1.count }
        guard runs.reduce(0, { $0 + $1.count }) >= count else {
            throw HFSError.unsupported("not enough free allocation blocks; files and metadata do not fit")
        }
        var remaining = count
        var result: [Extent] = []
        for run in runs where remaining > 0 {
            let used = min(remaining, run.count)
            result.append(Extent(start: run.start, count: used))
            for block in run.start..<(run.start + used) { free[block] = false }
            remaining -= used
        }
        if let limit, result.count > limit {
            throw HFSError.unsupported("extents-overflow tree needs more than three extents; this highly fragmented image remains read-only")
        }
        return result
    }
}
