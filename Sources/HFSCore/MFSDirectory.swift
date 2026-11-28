import Foundation

private enum MFSRecoveryError: Error {
    case overlappingFiles
}

struct MFSDirectory {
    let name: String
    let entries: [HFSEntry]
    let blockSize: Int
    let blocks: Int
    let freeBlocks: Int
    let allocationStart: Int
    let warnings: [String]

    init(image: Data, recovering: Bool = false) throws {
        let r = Binary(bytes: image)
        guard [409_600, 819_200].contains(image.count), try r.u16(1024) == 0xd2d7 else {
            throw HFSError.unsupported("MFS reading currently supports 400K and 800K images only")
        }
        let directoryStart = Int(try r.u16(1038)) * 512
        let directoryEnd = directoryStart + Int(try r.u16(1040)) * 512
        let blockSize = Int(try r.u32(1044))
        let blocks = Int(try r.u16(1042))
        let allocationStart = Int(try r.u16(1052)) * 512
        let freeBlocks = Int(try r.u16(1058))
        guard blocks > 0, blocks <= 4094, freeBlocks <= blocks,
              blockSize >= 512, blockSize % 512 == 0,
              directoryStart >= 1088 + (blocks * 3 + 1) / 2,
              directoryEnd > directoryStart, directoryEnd <= allocationStart,
              allocationStart <= image.count,
              blocks <= (image.count - allocationStart) / blockSize else {
            throw HFSError.invalid("MFS allocation geometry is invalid")
        }
        let name = try r.name(1060, maximum: 27)
        guard !name.isEmpty else { throw HFSError.invalid("empty MFS volume name") }
        self.name = name
        self.blockSize = blockSize
        self.blocks = blocks
        self.freeBlocks = freeBlocks
        self.allocationStart = allocationStart
        func date(_ offset: Int) throws -> Date {
            Date(timeIntervalSince1970: Double(try r.u32(offset)) - 2_082_844_800)
        }
        func link(_ block: Int) throws -> Int {
            let index = block - 2
            let value = Int(try r.u16(1088 + index * 3 / 2))
            return index % 2 == 0 ? value >> 4 : value & 0x0fff
        }
        var claimed = Set<Int>()
        var currentFileBlocks = Set<Int>()
        func extents(start: Int, logical: Int, physical: Int) throws -> [Extent] {
            guard logical <= physical, physical <= image.count, physical % blockSize == 0 else {
                throw HFSError.invalid("invalid MFS fork length")
            }
            var result: [Extent] = []
            var block = start
            for _ in 0..<(physical / blockSize) {
                guard block >= 2, block < blocks + 2 else { throw HFSError.invalid("MFS fork block out of bounds") }
                guard currentFileBlocks.insert(block).inserted else {
                    throw HFSError.invalid("MFS fork chain is cyclic or overlaps the file's other fork")
                }
                guard claimed.insert(block).inserted else { throw MFSRecoveryError.overlappingFiles }
                result.append(Extent(start: block - 2, count: 1))
                block = try link(block)
            }
            guard block == (physical == 0 ? 0 : 1) else {
                throw HFSError.invalid("MFS fork chain length disagrees with its allocation")
            }
            return result
        }
        var entries = [HFSEntry(id: 2, parentID: 1, name: name, isDirectory: true, isLocked: false,
                               dataSize: 0, resourceSize: 0, finderInfo: Data(repeating: 0, count: 32),
                               createdAt: try date(1026), modifiedAt: try date(1030),
                               dataExtents: [], resourceExtents: [], dataAllocatedSize: 0,
                               resourceAllocatedSize: 0, catalogOffset: -1)]
        var fileNumbers = Set<UInt32>()
        var warnings: [String] = []
        var observed = 0
        let fileCount = Int(try r.u16(1036))
        var offset = directoryStart
        while offset < directoryEnd {
            let flags = try r.u8(offset)
            if flags & 0x80 == 0 {
                offset = (offset / 512 + 1) * 512
                continue
            }
            guard offset + 51 <= min(directoryEnd, (offset / 512 + 1) * 512) else {
                if !recovering { throw HFSError.invalid("MFS directory entry crosses a sector") }
                warnings.append("Directory sector \(offset / 512): unreadable record; remaining items in this sector are hidden.")
                offset = (offset / 512 + 1) * 512
                continue
            }
            let length = Int(try r.u8(offset + 50))
            guard length > 0, length <= 63, offset % 512 + 51 + length <= 512 else {
                if !recovering { throw HFSError.invalid("invalid MFS filename length") }
                warnings.append("Directory sector \(offset / 512): invalid filename; remaining items in this sector are hidden.")
                offset = (offset / 512 + 1) * 512
                continue
            }
            let filename = try r.name(offset + 50, maximum: 63)
            let number = try r.u32(offset + 18)
            observed += 1
            guard number > 0, fileNumbers.insert(number).inserted, observed <= fileCount else {
                throw HFSError.invalid("duplicate MFS file number or inconsistent file count")
            }
            let nextOffset = (offset + 51 + length + 1) & ~1
            currentFileBlocks.removeAll()
            do {
            let dataSize = Int(try r.u32(offset + 24))
            let dataPhysical = Int(try r.u32(offset + 28))
            let resourceSize = Int(try r.u32(offset + 34))
            let resourcePhysical = Int(try r.u32(offset + 38))
            let dataExtents = try extents(start: Int(r.u16(offset + 22)), logical: dataSize, physical: dataPhysical)
            let resourceExtents = try extents(start: Int(r.u16(offset + 32)), logical: resourceSize, physical: resourcePhysical)
            // MFS file numbers can collide with HFS's root ID; expose stable per-directory IDs.
            entries.append(HFSEntry(id: UInt32(entries.count + 15), parentID: 2, name: filename,
                                    isDirectory: false, isLocked: flags & 1 != 0,
                                    dataSize: dataSize, resourceSize: resourceSize,
                                    finderInfo: try r.data(offset + 2, 16) + Data(repeating: 0, count: 16),
                                    createdAt: try date(offset + 42), modifiedAt: try date(offset + 46),
                                    dataExtents: dataExtents, resourceExtents: resourceExtents,
                                    dataAllocatedSize: dataPhysical, resourceAllocatedSize: resourcePhysical,
                                    catalogOffset: offset))
            } catch {
                if error is MFSRecoveryError {
                    throw HFSError.invalid("MFS allocation blocks overlap between files; recovery cannot safely identify file contents")
                }
                guard recovering else { throw error }
                warnings.append("\(filename) (file number \(number)): \(error)")
            }
            offset = nextOffset
        }
        if observed != fileCount {
            guard recovering else { throw HFSError.invalid("incomplete MFS directory") }
            warnings.append("Directory file count is inconsistent; additional files may be missing.")
        }
        var free = 0
        for block in 2..<(blocks + 2) {
            let allocated = try link(block) != 0
            if !allocated { free += 1 }
            if allocated != claimed.contains(block) {
                guard recovering else { throw HFSError.invalid("unaccounted MFS allocation blocks") }
                if !warnings.contains("Allocation map does not match readable files.") {
                    warnings.append("Allocation map does not match readable files.")
                }
            }
        }
        if free != freeBlocks {
            guard recovering else { throw HFSError.invalid("MFS free-block count disagrees with allocation map") }
            warnings.append("MFS free-block count disagrees with allocation map.")
        }
        if let desktop = entries.first(where: { $0.name == "DeskTop" && $0.fileTypeName == "FNDR" && $0.creatorName == "ERIK" }),
           desktop.resourceSize > 0 {
            let data = try HFSVolume.read(image, extents: desktop.resourceExtents, size: desktop.resourceSize,
                                          blockSize: blockSize, allocationStart: allocationStart)
            let folders: MFSFinderFolders
            do { folders = try MFSFinderFolders(resourceData: data) }
            catch {
                guard recovering else { throw error }
                warnings.append("DeskTop: \(error); Finder folders cannot be recovered.")
                entries.removeAll { $0.id == desktop.id }
                self.entries = entries
                self.warnings = warnings
                return
            }
            entries = try entries.map { entry in
                guard !entry.isDirectory else { return entry }
                let folder = try Binary(bytes: entry.finderInfo).u16(14)
                return HFSEntry(id: entry.id, parentID: folders.folderIDs.contains(folder) ? MFSFinderFolders.folderBase + UInt32(folder) : 2,
                                name: entry.name, isDirectory: false, isLocked: entry.isLocked,
                                dataSize: entry.dataSize, resourceSize: entry.resourceSize, finderInfo: entry.finderInfo,
                                createdAt: entry.createdAt, modifiedAt: entry.modifiedAt, dataExtents: entry.dataExtents,
                                resourceExtents: entry.resourceExtents, dataAllocatedSize: entry.dataAllocatedSize,
                                resourceAllocatedSize: entry.resourceAllocatedSize, catalogOffset: entry.catalogOffset)
            }
            entries.append(contentsOf: folders.entries)
        }
        self.entries = entries
        self.warnings = warnings
    }
}
