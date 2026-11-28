import Foundation

extension HFSVolume {
    func replacingMFSFork(id: UInt32, fork: HFSFork, with replacement: Data, modifiedAt: Date,
                          allowDesktop: Bool = false) throws -> Data {
        guard supportsMFSForkReplacement else {
            throw HFSError.unsupported("MFS images with sector tags remain read-only")
        }
        let reader = Binary(bytes: sectorData)
        guard try reader.u16(1034) & 0x8080 == 0 else {
            throw HFSError.unsupported("MFS volume is locked")
        }
        let item = try entry(id: id)
        guard !item.isDirectory, !item.isLocked else {
            throw HFSError.unsupported("select an unlocked MFS file")
        }
        guard allowDesktop || !(item.name == "DeskTop" && item.fileTypeName == "FNDR" && item.creatorName == "ERIK") else {
            throw HFSError.unsupported("Finder's DeskTop metadata cannot be replaced directly")
        }
        guard replacement.count <= sectorData.count else { throw HFSError.unsupported("replacement fork exceeds image size") }
        let timestamp = try insertionTimestamp(modifiedAt)
        let extents = fork == .data ? item.dataExtents : item.resourceExtents
        var image = sectorData
        let needed = (replacement.count + allocationBlockSize - 1) / allocationBlockSize
        var blocks = extents.flatMap { extent in Array(extent.start..<(extent.start + extent.count)) }
        let released = Array(blocks.dropFirst(needed))
        if blocks.count > needed { blocks.removeLast(blocks.count - needed) }
        func mapValue(_ block: Int) -> Int {
            let offset = 1088 + block * 3 / 2
            let word = Int(image[offset]) << 8 | Int(image[offset + 1])
            return block % 2 == 0 ? word >> 4 : word & 0x0fff
        }
        func setMap(_ block: Int, _ value: Int) {
            let offset = 1088 + block * 3 / 2
            if block % 2 == 0 {
                image[offset] = UInt8(value >> 4)
                image[offset + 1] = (image[offset + 1] & 0x0f) | UInt8((value & 0x0f) << 4)
            } else {
                image[offset] = (image[offset] & 0xf0) | UInt8(value >> 8)
                image[offset + 1] = UInt8(value & 0xff)
            }
        }
        if needed > blocks.count {
            for block in 0..<totalAllocationBlocks where mapValue(block) == 0 {
                blocks.append(block)
                if blocks.count == needed { break }
            }
            guard blocks.count == needed else { throw HFSError.unsupported("not enough free MFS allocation blocks for replacement") }
        }
        for block in released { setMap(block, 0) }
        for (index, block) in blocks.enumerated() {
            setMap(block, index + 1 == blocks.count ? 1 : blocks[index + 1] + 2)
        }
        var consumed = 0
        for block in blocks {
            let count = min(allocationBlockSize, replacement.count - consumed)
            let offset = allocationStart + block * allocationBlockSize
            image.replaceSubrange(offset..<(offset + count), with: replacement[consumed..<(consumed + count)])
            consumed += count
        }
        guard consumed == replacement.count else { throw HFSError.invalid("incomplete MFS fork mapping") }
        let record = item.catalogOffset + (fork == .data ? 22 : 32)
        image.put16(UInt16(blocks.first.map { $0 + 2 } ?? 0), at: record)
        image.put32(UInt32(replacement.count), at: record + 2)
        image.put32(UInt32(needed * allocationBlockSize), at: record + 6)
        image.put16(UInt16(freeAllocationBlocks + extents.reduce(0) { $0 + $1.count } - needed), at: 1058)
        image.put32(timestamp, at: item.catalogOffset + 46)
        let result = try container.replacingSectors(with: image)
        let checked = try HFSVolume(data: result)
        for original in entries where !original.isDirectory {
            let copy = try checked.entry(id: original.id)
            guard copy.name == original.name, copy.finderInfo == original.finderInfo,
                  copy.createdAt == original.createdAt, copy.isLocked == original.isLocked,
                  copy.dataSize == (original.id == id && fork == .data ? replacement.count : original.dataSize),
                  copy.resourceSize == (original.id == id && fork == .resource ? replacement.count : original.resourceSize),
                  copy.modifiedAt == (original.id == id
                    ? Date(timeIntervalSince1970: Double(timestamp) - 2_082_844_800) : original.modifiedAt) else {
                throw HFSError.invalid("MFS replacement changed unrelated metadata")
            }
            for kind in [HFSFork.data, .resource] {
                let expectedData = original.id == id && kind == fork ? replacement : try data(for: original, fork: kind)
                guard try checked.data(for: copy, fork: kind) == expectedData else {
                    throw HFSError.invalid("MFS replacement changed another fork")
                }
            }
        }
        return result
    }
}
