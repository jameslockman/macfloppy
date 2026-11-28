import Foundation

public enum HFSFloppyCapacity: Int, Sendable {
    case doubleDensity800K = 819_200
    case highDensity1440K = 1_474_560
}

public enum MFSFloppyCapacity: Int, Sendable {
    case singleSided400K = 409_600
    case doubleSided800K = 819_200
}

public extension HFSVolume {
    /// Creates an empty, nonbootable raw MFS image, not a physical disk.
    static func blankMFSImage(name: String, createdAt: Date = Date(),
                              capacity: MFSFloppyCapacity = .singleSided400K) throws -> Data {
        let name = try HFSName(name)
        guard name.bytes.count <= 27 else {
            throw HFSError.unsupported("volume name must be at most 27 Mac Roman bytes")
        }
        let timestamp = try insertionTimestamp(createdAt)
        let sectors = capacity.rawValue / 512
        let directorySectors = 12
        let directoryStart = capacity == .singleSided400K ? 4 : 5
        let allocationStart = directoryStart + directorySectors
        let blocks = (sectors - allocationStart - 2) / 2
        guard 1088 + (blocks * 3 + 1) / 2 <= directoryStart * 512 else {
            throw HFSError.invalid("MFS allocation map overlaps directory")
        }
        var image = Data(repeating: 0, count: capacity.rawValue)
        image.put16(0xd2d7, at: 1024)
        image.put32(timestamp, at: 1026)
        image.put16(UInt16(directoryStart), at: 1038)
        image.put16(UInt16(directorySectors), at: 1040)
        image.put16(UInt16(blocks), at: 1042)
        image.put32(1024, at: 1044)
        image.put32(8192, at: 1048)
        image.put16(UInt16(allocationStart), at: 1052)
        image.put32(1, at: 1054)
        image.put16(UInt16(blocks), at: 1058)
        image[1060] = UInt8(name.bytes.count)
        image.replaceSubrange(1061..<(1061 + name.bytes.count), with: name.bytes)
        let volume = try HFSVolume(data: image)
        guard volume.fileSystem == .mfs, volume.volumeName == name.value,
              volume.entries.count == 1, volume.freeAllocationBlocks == blocks else {
            throw HFSError.invalid("blank MFS image verification failed")
        }
        return image
    }

    /// Creates an empty, nonbootable raw classic-HFS image, not a physical disk.
    static func blankFloppyImage(name: String, createdAt: Date = Date(),
                                 capacity: HFSFloppyCapacity = .highDensity1440K) throws -> Data {
        let name = try HFSName(name)
        guard name.bytes.count <= 27 else {
            throw HFSError.unsupported("volume name must be at most 27 Mac Roman bytes")
        }
        let timestamp = try insertionTimestamp(createdAt)
        let template = Data(repeating: 0, count: 512)
        var rootKey = Data(repeating: 0, count: (8 + name.bytes.count) & ~1)
        rootKey[0] = UInt8(6 + name.bytes.count)
        rootKey.put32(1, at: 2)
        rootKey[6] = UInt8(name.bytes.count)
        rootKey.replaceSubrange(7..<(7 + name.bytes.count), with: name.bytes)
        var root = Data(repeating: 0, count: 70)
        root[0] = 1
        root.put32(2, at: 6)
        root.put32(timestamp, at: 10)
        root.put32(timestamp, at: 14)

        var threadKey = Data(repeating: 0, count: 8)
        threadKey[0] = 6
        threadKey.put32(2, at: 2)
        var thread = Data(repeating: 0, count: 46)
        thread[0] = 3
        thread.put32(1, at: 10)
        thread[14] = UInt8(name.bytes.count)
        thread.replaceSubrange(15..<(15 + name.bytes.count), with: name.bytes)

        var treeTemplate = template
        treeTemplate.put32(1024, at: 46)
        let overflow = try HFSBTreeWriter.build([], kind: .extents, template: treeTemplate, blockSize: 512)
        let catalog = try HFSBTreeWriter.build([rootKey + root, threadKey + thread],
                                                kind: .catalog, template: treeTemplate, blockSize: 512)
        guard overflow.count == 1024, catalog.count == 1024 else {
            throw HFSError.invalid("unexpected blank HFS tree size")
        }
        let allocationBlocks = capacity.rawValue / 512 - 6
        let freeBlocks = allocationBlocks - 4
        var image = Data(repeating: 0, count: capacity.rawValue)
        image.put16(0x4244, at: 1024)
        image.put32(timestamp, at: 1026)
        image.put32(timestamp, at: 1030)
        image.put16(0x0100, at: 1034)
        image.put16(3, at: 1038)
        image.put16(4, at: 1040)
        image.put16(UInt16(allocationBlocks), at: 1042)
        image.put32(512, at: 1044)
        image.put32(512, at: 1048)
        image.put16(4, at: 1052)
        image.put32(16, at: 1054)
        image.put16(UInt16(freeBlocks), at: 1058)
        image[1060] = UInt8(name.bytes.count)
        image.replaceSubrange(1061..<(1061 + name.bytes.count), with: name.bytes)
        image.put32(1024, at: 1098)
        image.put32(1024, at: 1102)
        image.put32(1024, at: 1154)
        image.put16(2, at: 1160)
        image.put32(1024, at: 1170)
        image.put16(2, at: 1174)
        image.put16(2, at: 1176)
        image[1536] = 0xf0
        image.replaceSubrange(2048..<3072, with: overflow)
        image.replaceSubrange(3072..<4096, with: catalog)
        image.replaceSubrange((image.count - 1024)..<(image.count - 512),
                              with: image.subdata(in: 1024..<1536))

        let volume = try HFSVolume(data: image)
        try volume.validateWriteAllocation()
        guard volume.volumeName == name.value, volume.entries.count == 1,
              volume.freeAllocationBlocks == freeBlocks else {
            throw HFSError.invalid("blank image verification failed")
        }
        return image
    }

    /// Repairs only the exact misplaced-clump signature of older MacFloppy blank images.
    func repairingLegacyBlankImageMetadata() throws -> Data? {
        guard fileSystem == .hfs else { return nil }
        let reader = Binary(bytes: sectorData)
        guard allocationBlockSize == 512, allocationStart == 2048,
              sectorData.prefix(1024).allSatisfy({ $0 == 0 }),
              try reader.u32(1048) == 512,
              try reader.u32(1098) == 0, try reader.u32(1102) == 0,
              try reader.data(1116, 32) == Data([
                0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                0, 0, 4, 0, 0, 0, 4, 0, 0, 0, 0, 0,
                0, 0, 0, 0, 0, 0, 0, 0
              ]) else { return nil }
        guard supportsForkReplacement, cleanlyUnmounted, try reader.u16(1034) & 0x8080 == 0 else {
            throw HFSError.unsupported("legacy image metadata repair requires a clean, unlocked, untagged image")
        }
        try validateWriteAllocation()
        var repaired = sectorData
        repaired.put32(1024, at: 1098)
        repaired.put32(1024, at: 1102)
        repaired.replaceSubrange(1116..<1148, with: Data(repeating: 0, count: 32))
        if try reader.u16(repaired.count - 1024) == 0x4244 {
            repaired.replaceSubrange((repaired.count - 1024)..<(repaired.count - 512),
                                     with: repaired.subdata(in: 1024..<1536))
        }
        let wrapped = try container.replacingSectors(with: repaired)
        try HFSVolume(data: wrapped).validateWriteAllocation()
        return wrapped
    }
}
