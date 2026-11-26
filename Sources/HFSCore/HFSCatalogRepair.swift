import Foundation

public extension HFSVolume {
    /// Reconstructs damaged catalog leaf offset tables in a copy; other corruption is refused.
    static func repairingCatalogLeafOffsets(in data: Data) throws -> Data {
        let container = try DiskImage(data: Data(data))
        let image = container.sectors
        let r = Binary(bytes: image)
        guard container.supportsForkReplacement, image.count >= 2048,
              image.count <= maximumImageSize, try r.u16(1024) == 0x4244,
              try r.u16(1034) & 0x8180 == 0x0100 else {
            throw HFSError.unsupported("catalog repair requires a clean, unlocked, untagged classic-HFS image")
        }
        let blockSize = Int(try r.u32(1044))
        let blocks = Int(try r.u16(1042))
        let start = Int(try r.u16(1052)) * 512
        guard blockSize >= 512, blockSize % 512 == 0, blocks > 0,
              start >= 2048, start <= image.count - 1024,
              blocks <= (image.count - 1024 - start) / blockSize else {
            throw HFSError.invalid("invalid allocation geometry")
        }
        let extents = try Self.extents(r, at: 1158, blocks: blocks)
        let overflowData = try Self.read(image, extents: extents, size: Int(r.u32(1154)),
                                         blockSize: blockSize, allocationStart: start)
        try HFSBTreeWriter.validate(overflowData, kind: .extents)
        var overflow: [ExtentKey: [Extent]] = [:]
        for record in try BTree(data: overflowData).records {
            let rr = Binary(bytes: record.bytes)
            guard try rr.u8(0) == 7, try rr.u8(1) == 0 || rr.u8(1) == 255 else {
                throw HFSError.invalid("invalid extent key")
            }
            let key = ExtentKey(id: try rr.u32(2), resource: try rr.u8(1) == 255,
                                start: Int(try rr.u16(6)))
            guard overflow[key] == nil else { throw HFSError.invalid("duplicate extent key") }
            overflow[key] = try Self.extents(rr, at: 8, blocks: blocks)
        }
        let initial = try Self.extents(r, at: 1174, blocks: blocks)
        let size = Int(try r.u32(1170))
        let catalogExtents = try Self.resolve(initial, id: 4, resource: false, size: size,
                                              blockSize: blockSize, overflow: overflow)
        var catalog = try Self.read(image, extents: catalogExtents, size: size,
                                    blockSize: blockSize, allocationStart: start)
        let tree = Binary(bytes: catalog)
        guard catalog.count >= 512, try tree.u8(8) == 1, try tree.u16(32) == 512 else {
            throw HFSError.invalid("invalid catalog header")
        }
        let total = Int(try tree.u32(36))
        guard total > 0, total <= catalog.count / 512 else { throw HFSError.invalid("invalid catalog size") }
        var node = Int(try tree.u32(24))
        var previous = 0
        var visited = Set<Int>()
        var changed = false
        while node != 0 {
            guard node > 0, node < total, visited.insert(node).inserted else {
                throw HFSError.invalid("invalid catalog leaf chain")
            }
            let base = node * 512
            let count = Int(try tree.u16(base + 10))
            guard try tree.u8(base + 8) == 255, try tree.u8(base + 9) == 1,
                  try tree.u32(base + 4) == previous, count > 0, count <= 248 else {
                throw HFSError.invalid("invalid catalog leaf descriptor")
            }
            let table = 512 - (count + 1) * 2
            let existing = try (0...count).map { Int(try tree.u16(base + 510 - $0 * 2)) }
            let validOffsets = existing.first == 14 && zip(existing, existing.dropFirst()).allSatisfy {
                $0 < $1 && $0 % 2 == 0 && $1 % 2 == 0 && $1 <= table
            }
            if validOffsets {
                previous = node
                node = Int(try tree.u32(base))
                continue
            }
            var offsets: [Int] = [14]
            var position = 14
            for _ in 0..<count {
                guard position + 8 <= table else { throw HFSError.invalid("cannot reconstruct catalog record") }
                let keyLength = Int(try tree.u8(base + position))
                let nameLength = Int(try tree.u8(base + position + 6))
                guard keyLength >= 6 + nameLength, keyLength <= 37, nameLength <= 31 else {
                    throw HFSError.invalid("cannot reconstruct catalog key")
                }
                let body = position + ((keyLength + 2) & ~1)
                guard body < table else { throw HFSError.invalid("cannot reconstruct catalog record") }
                let kind = try tree.u8(base + body)
                let length: Int
                switch kind {
                case 1: length = 70
                case 2: length = 102
                case 3, 4: length = 46
                default: throw HFSError.invalid("cannot reconstruct catalog record type")
                }
                position = body + length
                guard position <= table else { throw HFSError.invalid("catalog record overlaps offset table") }
                offsets.append(position)
            }
            for (index, offset) in offsets.enumerated() {
                let location = base + 510 - index * 2
                if try tree.u16(location) != offset {
                    catalog.put16(UInt16(offset), at: location)
                    changed = true
                }
            }
            previous = node
            node = Int(try tree.u32(base))
        }
        guard changed else { throw HFSError.invalid("no damaged catalog leaf offsets found") }
        try HFSBTreeWriter.validate(catalog, kind: .catalog)
        var result = image
        var consumed = 0
        for extent in catalogExtents {
            let bytes = min(extent.count * blockSize, catalog.count - consumed)
            guard bytes > 0 else { break }
            let offset = start + extent.start * blockSize
            result.replaceSubrange(offset..<(offset + bytes), with: catalog[consumed..<(consumed + bytes)])
            consumed += bytes
        }
        guard consumed == catalog.count else { throw HFSError.invalid("incomplete catalog extent mapping") }
        let wrapped = try container.replacingSectors(with: result)
        do {
            let volume = try HFSVolume(data: wrapped)
            try volume.validateWriteAllocation()
            try volume.validateCatalogThreads(BTree(data: catalog).records.map(\.bytes))
        } catch {
            throw HFSError.invalid("""
                Catalog leaf offsets were reconstructed in a temporary in-memory copy, but further validation found additional damage:
                \(error)
                Offset reconstruction cannot recover missing or overwritten file metadata. No repaired image was returned.
                """)
        }
        return wrapped
    }
}
