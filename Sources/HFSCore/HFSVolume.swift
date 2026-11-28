import Foundation

public enum HFSFork: Sendable {
    case data, resource
}

public enum MacintoshFileSystem: String, Sendable {
    case hfs = "HFS"
    case mfs = "MFS"
}

public struct HFSEntry: Sendable, Identifiable {
    public let id: UInt32
    public let parentID: UInt32
    public let name: String
    public let isDirectory: Bool
    public let isLocked: Bool
    public let dataSize: Int
    public let resourceSize: Int
    public let finderInfo: Data
    public let createdAt: Date
    public let modifiedAt: Date
    let dataExtents: [Extent]
    let resourceExtents: [Extent]
    let dataAllocatedSize: Int
    let resourceAllocatedSize: Int
    let catalogOffset: Int
}

struct Extent: Sendable {
    let start: Int
    let count: Int
}

struct ExtentKey: Hashable, Sendable {
    let id: UInt32
    let resource: Bool
    let start: Int
}

public struct HFSVolume: Sendable {
    public static let maximumImageSize = 32 * 1024 * 1024
    public let volumeName: String
    public let entries: [HFSEntry]
    public let allocationBlockSize: Int
    public let totalAllocationBlocks: Int
    public let freeAllocationBlocks: Int
    public let cleanlyUnmounted: Bool
    public let imageFormat: HFSImageFormat
    public let fileSystem: MacintoshFileSystem
    public let recoveryWarnings: [String]
    public var supportsForkReplacement: Bool { fileSystem == .hfs && recoveryWarnings.isEmpty && container.supportsForkReplacement }
    public var supportsMFSForkReplacement: Bool { fileSystem == .mfs && recoveryWarnings.isEmpty && container.supportsForkReplacement }
    public var sectorData: Data { image }
    let container: DiskImage
    private let image: Data
    let allocationStart: Int
    let bitmapStart: Int
    let overflow: [ExtentKey: [Extent]]
    let catalogExtents: [Extent]
    private let entryMap: [UInt32: HFSEntry]

    public init(data: Data, recovering: Bool = false) throws {
        let container = try DiskImage(data: Data(data))
        let data = container.sectors
        guard data.count >= 2048, data.count <= Self.maximumImageSize else {
            throw HFSError.unsupported("expected HFS sector data of 2 KiB to 32 MiB; found \(data.count) bytes")
        }
        if try Binary(bytes: data).u16(1024) == 0xd2d7 {
            let directory = try MFSDirectory(image: data, recovering: recovering)
            self.container = container
            image = data
            imageFormat = container.format
            fileSystem = .mfs
            recoveryWarnings = directory.warnings
            volumeName = directory.name
            entries = directory.entries
            entryMap = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
            allocationBlockSize = directory.blockSize
            totalAllocationBlocks = directory.blocks
            freeAllocationBlocks = directory.freeBlocks
            allocationStart = directory.allocationStart
            bitmapStart = 1088
            cleanlyUnmounted = false
            overflow = [:]
            catalogExtents = []
            return
        }
        self.container = container
        imageFormat = container.format
        fileSystem = .hfs
        let reader = Binary(bytes: data)
        guard try reader.u16(1024) == 0x4244 else {
            throw HFSError.unsupported("no classic HFS (BD) or MFS volume at sector 2 in \(container.format.rawValue); HFS+, FAT and partitioned images are not supported")
        }
        let embedded = try reader.u16(1024 + 124)
        guard embedded != 0x482b, embedded != 0x4858 else {
            throw HFSError.unsupported("HFS+ wrapper volume")
        }
        let size = Int(try reader.u32(1024 + 20))
        let blocks = Int(try reader.u16(1024 + 18))
        let start = Int(try reader.u16(1024 + 28)) * 512
        let bitmap = Int(try reader.u16(1024 + 14)) * 512
        let free = Int(try reader.u16(1024 + 34))
        guard size > 0, size % 512 == 0, size <= data.count, blocks > 0,
              free <= blocks, bitmap >= 1536, bitmap + (blocks + 7) / 8 <= start,
              start >= 2048, start <= data.count - 1024,
              blocks <= (data.count - 1024 - start) / size else {
            throw HFSError.invalid("invalid allocation geometry")
        }
        let volumeName = try reader.name(1024 + 36, maximum: 27)
        guard !volumeName.isEmpty else { throw HFSError.invalid("empty volume name") }
        self.volumeName = volumeName
        allocationBlockSize = size
        totalAllocationBlocks = blocks
        freeAllocationBlocks = free
        cleanlyUnmounted = try reader.u16(1024 + 10) & 0x0100 != 0
        image = data
        allocationStart = start
        bitmapStart = bitmap
        let initialOverflow = try Self.extents(reader, at: 1024 + 134, blocks: blocks)
        let overflowSize = Int(try reader.u32(1024 + 130))
        let overflowData = try Self.read(data, extents: initialOverflow, size: overflowSize,
                                         blockSize: size, allocationStart: start)
        var overflowMap: [ExtentKey: [Extent]] = [:]
        for record in try BTree(data: overflowData).records {
            let r = Binary(bytes: record.bytes)
            guard try r.u8(0) == 7 else { throw HFSError.invalid("invalid extent key length") }
            let fork = try r.u8(1)
            guard fork == 0 || fork == 255 else { throw HFSError.invalid("invalid extent fork type") }
            let key = ExtentKey(id: try r.u32(2), resource: fork == 255, start: Int(try r.u16(6)))
            guard overflowMap[key] == nil else { throw HFSError.invalid("duplicate extent key") }
            overflowMap[key] = try Self.extents(r, at: 8, blocks: blocks)
        }
        overflow = overflowMap
        let initialCatalog = try Self.extents(reader, at: 1024 + 150, blocks: blocks)
        let catalogSize = Int(try reader.u32(1024 + 146))
        let resolvedCatalog = try Self.resolve(initialCatalog, id: 4, resource: false,
                                               size: catalogSize, blockSize: size, overflow: overflowMap)
        catalogExtents = resolvedCatalog
        let catalog = try Self.read(data, extents: resolvedCatalog, size: catalogSize,
                                    blockSize: size, allocationStart: start)
        var entries: [HFSEntry] = []
        var warnings: [String] = []
        var ids = Set<UInt32>()
        for record in try BTree(data: catalog).records {
          do {
            let r = Binary(bytes: record.bytes)
            let keyLength = Int(try r.u8(0))
            guard keyLength >= 6, keyLength <= 37 else { throw HFSError.invalid("invalid catalog key length") }
            let nameLength = Int(try r.u8(6))
            guard 6 + nameLength <= keyLength else { throw HFSError.invalid("catalog name exceeds key") }
            let name = try r.name(6, maximum: 31)
            let parent = try r.u32(2)
            let body = (keyLength + 2) & ~1
            let kind = try r.u8(body)
            if kind == 3 || kind == 4 { continue }
            guard kind == 1 || kind == 2, !name.isEmpty else {
                throw HFSError.invalid("invalid catalog record")
            }
            let directory = kind == 1
            _ = try r.range(body, directory ? 70 : 102)
            let id = try r.u32(body + (directory ? 6 : 20))
            guard id == 2 || id >= 16 else { throw HFSError.invalid("reserved catalog ID") }
            guard ids.insert(id).inserted else { throw HFSError.invalid("duplicate catalog ID") }
            let dataSize = directory ? 0 : Int(try r.u32(body + 26))
            let resourceSize = directory ? 0 : Int(try r.u32(body + 36))
            let dataAllocatedSize = directory ? 0 : Int(try r.u32(body + 30))
            let resourceAllocatedSize = directory ? 0 : Int(try r.u32(body + 40))
            guard dataSize <= dataAllocatedSize, resourceSize <= resourceAllocatedSize,
                  dataAllocatedSize <= data.count, resourceAllocatedSize <= data.count,
                  dataAllocatedSize % size == 0, resourceAllocatedSize % size == 0 else {
                throw HFSError.invalid("""
                    invalid fork physical length for catalog item “\(name)” (ID \(id), catalog node \(record.offset / 512)).
                    Data fork: \(dataSize) bytes used, \(dataAllocatedSize) bytes allocated.
                    Resource fork: \(resourceSize) bytes used, \(resourceAllocatedSize) bytes allocated.
                    Each fork's used length must not exceed its allocation; allocations must fit within the \(data.count)-byte image and be multiples of the \(size)-byte allocation block size.
                    """)
            }
            let dataExtents = directory ? [] : try Self.extents(r, at: body + 74, blocks: blocks)
            let resourceExtents = directory ? [] : try Self.extents(r, at: body + 86, blocks: blocks)
            if !directory {
                for (resource, initial, allocated, logical) in [(false, dataExtents, dataAllocatedSize, dataSize),
                                                               (true, resourceExtents, resourceAllocatedSize, resourceSize)] {
                    let resolved = try Self.resolve(initial, id: id, resource: resource, size: allocated,
                                                    blockSize: size, overflow: overflowMap)
                    _ = try Self.read(data, extents: resolved, size: logical, blockSize: size, allocationStart: start)
                }
            }
            let info = try r.data(body + (directory ? 22 : 4), 16)
                + r.data(body + (directory ? 38 : 56), 16)
            let created = try r.u32(body + (directory ? 10 : 44))
            let modified = try r.u32(body + (directory ? 14 : 48))
            let locked = directory ? false : try r.u8(body + 2) & 1 != 0
            entries.append(HFSEntry(id: id, parentID: parent, name: name, isDirectory: directory, isLocked: locked,
                                    dataSize: dataSize, resourceSize: resourceSize, finderInfo: info,
                                    createdAt: Self.date(created), modifiedAt: Self.date(modified),
                                    dataExtents: dataExtents, resourceExtents: resourceExtents,
                                    dataAllocatedSize: dataAllocatedSize, resourceAllocatedSize: resourceAllocatedSize,
                                    catalogOffset: record.offset + body))
          } catch {
            guard recovering else { throw error }
            if case HFSError.invalid("duplicate catalog ID") = error { throw error }
            let r = Binary(bytes: record.bytes)
            let label = (try? r.name(6, maximum: 31)) ?? "unknown item"
            warnings.append("Catalog node \(record.offset / 512), \(label): \(error)")
          }
        }
        guard let root = entries.first(where: { $0.id == 2 }), root.isDirectory, root.parentID == 1 else {
            throw HFSError.invalid("missing root directory")
        }
        let directories = Dictionary(uniqueKeysWithValues: entries.filter(\.isDirectory).map { ($0.id, $0) })
        var valid: [HFSEntry] = []
        for entry in entries where entry.id != 2 {
            var ancestor = entry.parentID
            var visited: Set<UInt32> = [entry.id]
            var validHierarchy = true
            while ancestor != 2 {
                guard visited.insert(ancestor).inserted, let parent = directories[ancestor] else {
                    validHierarchy = false
                    break
                }
                ancestor = parent.parentID
            }
            if validHierarchy { valid.append(entry) }
            else if recovering { warnings.append("\(entry.name) (ID \(entry.id)): missing or cyclic parent folder") }
            else { throw HFSError.invalid("orphaned or cyclic catalog hierarchy") }
        }
        entries = [root] + valid
        if recovering && !warnings.isEmpty {
            var owners: [Int: UInt32] = [:]
            var unsafe = Set<UInt32>()
            for extent in initialOverflow + resolvedCatalog {
                for block in extent.start..<(extent.start + extent.count) { owners[block] = 2 }
            }
            for item in entries where !item.isDirectory {
                for (resource, initial, allocated) in [(false, item.dataExtents, item.dataAllocatedSize),
                                                        (true, item.resourceExtents, item.resourceAllocatedSize)] {
                    let extents = try Self.resolve(initial, id: item.id, resource: resource, size: allocated,
                                                   blockSize: size, overflow: overflowMap)
                    for extent in extents {
                        for block in extent.start..<(extent.start + extent.count) {
                            if let owner = owners[block] {
                                unsafe.insert(item.id)
                                if owner != 2 { unsafe.insert(owner) }
                            } else { owners[block] = item.id }
                            if try reader.u8(bitmap + block / 8) & (0x80 >> (block % 8)) == 0 {
                                unsafe.insert(item.id)
                            }
                        }
                    }
                }
            }
            entries.removeAll { item in
                guard unsafe.contains(item.id) else { return false }
                warnings.append("\(item.name) (ID \(item.id)): overlapping or unallocated fork blocks.")
                return true
            }
        }
        self.entries = entries
        recoveryWarnings = warnings
        entryMap = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        // Validate fork mappings before exposing any part of a damaged catalog.
        for entry in entries where !entry.isDirectory {
            _ = try self.data(for: entry)
            _ = try self.data(for: entry, fork: .resource)
        }
    }

    public func entry(id: UInt32) throws -> HFSEntry {
        guard let entry = entryMap[id] else { throw HFSError.notFound(id) }
        return entry
    }

    public func data(for entry: HFSEntry, fork: HFSFork = .data) throws -> Data {
        let owned = try self.entry(id: entry.id)
        guard !owned.isDirectory else { throw HFSError.unsupported("directories do not have file forks") }
        let resource = fork == .resource
        let size = resource ? owned.resourceSize : owned.dataSize
        let extents = try Self.resolve(resource ? owned.resourceExtents : owned.dataExtents,
                                       id: owned.id, resource: resource,
                                       size: resource ? owned.resourceAllocatedSize : owned.dataAllocatedSize,
                                       blockSize: allocationBlockSize, overflow: overflow)
        return try Self.read(image, extents: extents, size: size,
                             blockSize: allocationBlockSize, allocationStart: allocationStart)
    }

    /// Replaces an existing fork in a COPY of the image, without allocating blocks or resizing.
    public func replacingFork(id: UInt32, fork: HFSFork, with replacement: Data,
                              modifiedAt: Date = Date()) throws -> Data {
        if fileSystem == .mfs {
            return try replacingMFSFork(id: id, fork: fork, with: replacement, modifiedAt: modifiedAt)
        }
        guard supportsForkReplacement else {
            throw HFSError.unsupported("Disk Copy 4.2 images with sector tags are read-only; edits could invalidate tag metadata")
        }
        guard cleanlyUnmounted else { throw HFSError.unsupported("image was not cleanly unmounted; writes refused") }
        let attributes = try Binary(bytes: image).u16(1034)
        guard attributes & 0x8080 == 0 else { throw HFSError.unsupported("volume is locked") }
        let entry = try self.entry(id: id)
        guard !entry.isDirectory else { throw HFSError.unsupported("cannot replace a directory fork") }
        let resource = fork == .resource
        let size = resource ? entry.resourceSize : entry.dataSize
        guard replacement.count == size else {
            throw HFSError.unsupported("replacement must have exactly \(size) bytes; allocation/resizing is not implemented")
        }
        let physicalRecord = try physicalOffset(entry.catalogOffset, in: catalogExtents)
        guard image[physicalRecord + 2] & 1 == 0 else { throw HFSError.unsupported("file is locked") }
        let extents = try Self.resolve(resource ? entry.resourceExtents : entry.dataExtents,
                                       id: id, resource: resource,
                                       size: resource ? entry.resourceAllocatedSize : entry.dataAllocatedSize,
                                       blockSize: allocationBlockSize, overflow: overflow)
        try validateWriteAllocation()
        var result = image
        var consumed = 0
        for extent in extents {
            let count = min(extent.count * allocationBlockSize, size - consumed)
            guard count > 0 else { break }
            let start = allocationStart + extent.start * allocationBlockSize
            result.replaceSubrange(start..<(start + count), with: replacement[consumed..<(consumed + count)])
            consumed += count
        }
        let seconds = modifiedAt.timeIntervalSince1970 + 2_082_844_800
        guard seconds >= 0, seconds <= Double(UInt32.max) else { throw HFSError.invalid("date outside HFS range") }
        let timestamp = UInt32(seconds)
        result.put32(timestamp, at: try physicalOffset(entry.catalogOffset + 48, in: catalogExtents))
        result.put32(timestamp, at: 1024 + 6)
        let count = try Binary(bytes: image).u32(1024 + 70)
        result.put32(count &+ 1, at: 1024 + 70)
        // The alternate MDB is normally stale; update it only if it is a valid HFS MDB.
        if try Binary(bytes: result).u16(result.count - 1024) == 0x4244 {
            result.put32(timestamp, at: result.count - 1024 + 6)
            result.put32(count &+ 1, at: result.count - 1024 + 70)
        }
        let checked = try HFSVolume(data: result)
        guard try checked.data(for: checked.entry(id: id), fork: fork) == replacement else {
            throw HFSError.invalid("replacement verification failed")
        }
        return try container.replacingSectors(with: result)
    }

    private func physicalOffset(_ logical: Int, in extents: [Extent]) throws -> Int {
        var remaining = logical
        for extent in extents {
            let count = extent.count * allocationBlockSize
            if remaining < count { return allocationStart + extent.start * allocationBlockSize + remaining }
            remaining -= count
        }
        throw HFSError.invalid("catalog offset exceeds extents")
    }

    func validateWriteAllocation() throws {
        let reader = Binary(bytes: image)
        var claimed = Set<Int>()
        func claim(_ extents: [Extent]) throws {
            for extent in extents {
                for block in extent.start..<(extent.start + extent.count) {
                    guard claimed.insert(block).inserted,
                          try reader.u8(bitmapStart + block / 8) & (0x80 >> (block % 8)) != 0 else {
                        throw HFSError.invalid("overlapping or bitmap-free allocated blocks; writes refused")
                    }
                }
            }
        }
        try claim(Self.extents(reader, at: 1024 + 134, blocks: totalAllocationBlocks))
        try claim(catalogExtents)
        for entry in entries where !entry.isDirectory {
            for resource in [false, true] {
                let initial = resource ? entry.resourceExtents : entry.dataExtents
                let size = resource ? entry.resourceAllocatedSize : entry.dataAllocatedSize
                try claim(Self.resolve(initial, id: entry.id, resource: resource, size: size,
                                       blockSize: allocationBlockSize, overflow: overflow))
            }
        }
        for (key, extents) in overflow where key.id == 5 { try claim(extents) }
        var free = 0
        for block in 0..<totalAllocationBlocks {
            let allocated = try reader.u8(bitmapStart + block / 8) & (0x80 >> (block % 8)) != 0
            if !allocated { free += 1 }
            guard allocated == claimed.contains(block) else {
                throw HFSError.invalid("unaccounted allocation blocks; writes refused")
            }
        }
        guard free == freeAllocationBlocks else {
            throw HFSError.invalid("free-block count disagrees with bitmap; writes refused")
        }
    }

    private static func date(_ value: UInt32) -> Date {
        Date(timeIntervalSince1970: Double(value) - 2_082_844_800)
    }

    static func extents(_ reader: Binary, at offset: Int, blocks: Int) throws -> [Extent] {
        var result: [Extent] = []
        var ended = false
        for index in 0..<3 {
            let start = Int(try reader.u16(offset + index * 4))
            let count = Int(try reader.u16(offset + index * 4 + 2))
            if count == 0 {
                guard start == 0 else { throw HFSError.invalid("nonzero empty extent") }
                ended = true
            } else {
                guard !ended, start < blocks, count <= blocks - start else {
                    throw HFSError.invalid("extent outside allocation area")
                }
                result.append(Extent(start: start, count: count))
            }
        }
        return result
    }

    static func resolve(_ initial: [Extent], id: UInt32, resource: Bool, size: Int,
                                blockSize: Int, overflow: [ExtentKey: [Extent]]) throws -> [Extent] {
        var result = initial
        var count = initial.reduce(0) { $0 + $1.count }
        let required = (size + blockSize - 1) / blockSize
        while count < required {
            guard let next = overflow[ExtentKey(id: id, resource: resource, start: count)], !next.isEmpty else {
                throw HFSError.invalid("missing overflow extents for catalog ID \(id)")
            }
            result += next
            count += next.reduce(0) { $0 + $1.count }
            guard count <= 65535 else { throw HFSError.invalid("too many fork allocation blocks") }
        }
        return result
    }

    static func read(_ data: Data, extents: [Extent], size: Int,
                             blockSize: Int, allocationStart: Int) throws -> Data {
        guard size >= 0, size <= data.count else { throw HFSError.invalid("fork size exceeds image") }
        var result = Data()
        let reader = Binary(bytes: data)
        for extent in extents {
            let count = min(extent.count * blockSize, size - result.count)
            if count == 0 { break }
            result.append(try reader.data(allocationStart + extent.start * blockSize, count))
        }
        guard result.count == size else {
            throw HFSError.unsupported("fork requires unavailable extents (self-fragmented overflow trees are not supported)")
        }
        return result
    }
}
