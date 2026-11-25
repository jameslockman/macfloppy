import Foundation

enum HFSTreeKind {
    case catalog, extents
    var maximumKeyLength: Int { self == .catalog ? 37 : 7 }

    func key(_ record: Data) throws -> [UInt32] {
        let reader = Binary(bytes: record)
        let length = Int(try reader.u8(0))
        guard length <= maximumKeyLength else { throw HFSError.invalid("B-tree key is too long") }
        _ = try reader.range(0, (length + 2) & ~1)
        if self == .extents {
            guard length == 7, try reader.u8(1) == 0 || reader.u8(1) == 255 else {
                throw HFSError.invalid("invalid extent key")
            }
            return try [reader.u32(2), UInt32(reader.u8(1)), UInt32(reader.u16(6))]
        }
        let count = Int(try reader.u8(6))
        guard length >= 6, count <= 31, 6 + count <= length else {
            throw HFSError.invalid("invalid catalog key")
        }
        return try [reader.u32(2)] + HFSName.sortKey(reader.data(7, count))
    }

    func indexRecord(first: Data, child: Int) throws -> Data {
        let length = Int(try Binary(bytes: first).u8(0))
        let keySize = (length + 2) & ~1
        var record = Data(repeating: 0, count: maximumKeyLength + 1 + 4)
        record.replaceSubrange(0..<keySize, with: first.prefix(keySize))
        record[0] = UInt8(maximumKeyLength)
        record.put32(UInt32(child), at: maximumKeyLength + 1)
        return record
    }
}

enum HFSBTreeWriter {
    private struct Node {
        let id: Int
        let height: Int
        let rows: [Data]
    }

    static func build(_ records: [Data], kind: HFSTreeKind, template: Data,
                      blockSize: Int, minimumBytes: Int = 0) throws -> Data {
        guard template.count >= 512, blockSize >= 512, blockSize % 512 == 0 else {
            throw HFSError.invalid("invalid B-tree template or allocation size")
        }
        let sorted = try records.map { (key: try kind.key($0), bytes: $0) }
            .sorted { $0.key.lexicographicallyPrecedes($1.key) }
        for index in sorted.indices.dropFirst() where sorted[index - 1].key == sorted[index].key {
            throw HFSError.invalid("duplicate catalog or extent key; no records overwritten")
        }
        var nodes: [Node] = []
        var level: [Node] = []
        for rows in try groups(sorted.map(\.bytes)) {
            let node = Node(id: nodes.count + 1, height: 1, rows: rows)
            nodes.append(node)
            level.append(node)
        }
        let leaves = level
        while level.count > 1 {
            let rows = try level.map { try kind.indexRecord(first: $0.rows[0], child: $0.id) }
            let height = level[0].height + 1
            var next: [Node] = []
            for rows in try groups(rows) {
                let node = Node(id: nodes.count + 1, height: height, rows: rows)
                nodes.append(node)
                next.append(node)
            }
            level = next
        }
        let baseUsed = nodes.count + 1
        var mapNodes = 0
        var total = 0
        while true {
            let minimum = max(2, max((minimumBytes + 511) / 512, baseUsed + mapNodes))
            let alignment = blockSize / 512
            total = (minimum + alignment - 1) / alignment * alignment
            guard total <= HFSVolume.maximumImageSize / 512 else {
                throw HFSError.unsupported("B-tree exceeds maximum image size")
            }
            let needed = max(0, ((total + 7) / 8 - 256 + 493) / 494)
            if needed == mapNodes { break }
            mapNodes = needed
        }
        let used = baseUsed + mapNodes
        var bitmap = Data(repeating: 0, count: max(256, (total + 7) / 8))
        for id in 0..<used { bitmap[id / 8] |= UInt8(0x80 >> (id % 8)) }
        var output = Data(repeating: 0, count: total * 512)
        var header = Data(repeating: 0, count: 512)
        header.replaceSubrange(14..<248, with: template.subdata(in: 14..<248))
        header[8] = 1
        header.put16(3, at: 10)
        header.put16(14, at: 510)
        header.put16(120, at: 508)
        header.put16(248, at: 506)
        header.put16(504, at: 504)
        header.put16(UInt16(level.first?.height ?? 0), at: 14)
        header.put32(UInt32(level.first?.id ?? 0), at: 16)
        header.put32(UInt32(records.count), at: 20)
        header.put32(UInt32(leaves.first?.id ?? 0), at: 24)
        header.put32(UInt32(leaves.last?.id ?? 0), at: 28)
        header.put16(512, at: 32)
        header.put16(UInt16(kind.maximumKeyLength), at: 34)
        header.put32(UInt32(total), at: 36)
        header.put32(UInt32(total - used), at: 40)
        header.put32(mapNodes == 0 ? 0 : UInt32(baseUsed), at: 0)
        header.replaceSubrange(248..<504, with: bitmap.prefix(256))
        output.replaceSubrange(0..<512, with: header)
        for height in Set(nodes.map(\.height)) {
            let siblings = nodes.filter { $0.height == height }
            for (index, node) in siblings.enumerated() {
                let previous = index == 0 ? 0 : siblings[index - 1].id
                let next = index + 1 == siblings.count ? 0 : siblings[index + 1].id
                let bytes = try encodeNode(node.rows, kind: height == 1 ? 255 : 0,
                                           height: UInt8(height), previous: previous, next: next)
                output.replaceSubrange((node.id * 512)..<((node.id + 1) * 512), with: bytes)
            }
        }
        for index in 0..<mapNodes {
            let id = baseUsed + index
            var node = Data(repeating: 0, count: 512)
            node[8] = 2
            node.put16(1, at: 10)
            node.put16(14, at: 510)
            node.put16(508, at: 508)
            node.put32(index == 0 ? 0 : UInt32(id - 1), at: 4)
            node.put32(index + 1 == mapNodes ? 0 : UInt32(id + 1), at: 0)
            let start = 256 + index * 494
            let count = min(494, bitmap.count - start)
            node.replaceSubrange(14..<(14 + count), with: bitmap.subdata(in: start..<(start + count)))
            output.replaceSubrange((id * 512)..<((id + 1) * 512), with: node)
        }
        try validate(output, kind: kind)
        return output
    }

    private static func groups(_ rows: [Data]) throws -> [[Data]] {
        var groups: [[Data]] = []
        var current: [Data] = []
        var bytes = 14
        for row in rows {
            guard !row.isEmpty, row.count % 2 == 0, row.count <= 494 else {
                throw HFSError.invalid("invalid B-tree record size")
            }
            if bytes + row.count + (current.count + 2) * 2 > 512 {
                groups.append(current)
                current = []
                bytes = 14
            }
            current.append(row)
            bytes += row.count
        }
        if !current.isEmpty { groups.append(current) }
        return groups
    }

    private static func encodeNode(_ rows: [Data], kind: UInt8, height: UInt8,
                                   previous: Int, next: Int) throws -> Data {
        var node = Data(repeating: 0, count: 512)
        node.put32(UInt32(next), at: 0)
        node.put32(UInt32(previous), at: 4)
        node[8] = kind
        node[9] = height
        node.put16(UInt16(rows.count), at: 10)
        var offset = 14
        for (index, row) in rows.enumerated() {
            guard offset + row.count <= 512 - (rows.count + 1) * 2 else {
                throw HFSError.invalid("B-tree node overflow")
            }
            node.put16(UInt16(offset), at: 510 - index * 2)
            node.replaceSubrange(offset..<(offset + row.count), with: row)
            offset += row.count
        }
        node.put16(UInt16(offset), at: 510 - rows.count * 2)
        return node
    }

    /// Checks root/index traversal and node allocation, not just the reader's leaf chain.
    static func validate(_ data: Data, kind: HFSTreeKind) throws {
        let reader = Binary(bytes: data)
        let chain = try BTree(data: data).records.map(\.bytes)
        let total = Int(try reader.u32(36))
        let depth = Int(try reader.u16(14))
        guard try reader.u16(34) == kind.maximumKeyLength, depth <= 16 else {
            throw HFSError.invalid("invalid B-tree key size or depth")
        }
        var used: Set<Int> = [0]
        var leaves: [Data] = []
        func visit(_ id: Int, height: Int) throws -> [UInt32] {
            guard id > 0, id < total, height > 0, used.insert(id).inserted else {
                throw HFSError.invalid("cyclic or invalid B-tree index pointer")
            }
            let base = id * 512
            guard try reader.u8(base + 9) == height,
                  try reader.u8(base + 8) == (height == 1 ? 255 : 0) else {
                throw HFSError.invalid("invalid B-tree index height or kind")
            }
            let count = Int(try reader.u16(base + 10))
            guard count > 0, count <= 248 else { throw HFSError.invalid("invalid B-tree node count") }
            var first: [UInt32] = []
            var previous: [UInt32]?
            var expectedStart = 14
            for index in 0..<count {
                let start = Int(try reader.u16(base + 510 - index * 2))
                let end = Int(try reader.u16(base + 508 - index * 2))
                guard start == expectedStart, start < end, start % 2 == 0, end % 2 == 0,
                      end <= 512 - (count + 1) * 2 else {
                    throw HFSError.invalid("invalid index record bounds")
                }
                expectedStart = end
                let record = try reader.data(base + start, end - start)
                let key = try kind.key(record)
                if let previous, !previous.lexicographicallyPrecedes(key) {
                    throw HFSError.invalid("unsorted B-tree keys")
                }
                previous = key
                if index == 0 { first = key }
                if height == 1 {
                    leaves.append(record)
                } else {
                    let body = (Int(try Binary(bytes: record).u8(0)) + 2) & ~1
                    guard record.count == body + 4 else { throw HFSError.invalid("invalid index record length") }
                    let child = Int(try Binary(bytes: record).u32(body))
                    guard try visit(child, height: height - 1) == key else {
                        throw HFSError.invalid("index key does not match child")
                    }
                }
            }
            return first
        }
        let root = Int(try reader.u32(16))
        if depth == 0 {
            guard root == 0, chain.isEmpty else { throw HFSError.invalid("invalid empty B-tree") }
        } else {
            _ = try visit(root, height: depth)
        }
        guard leaves == chain else { throw HFSError.invalid("root traversal disagrees with leaf chain") }
        for pair in zip(chain, chain.dropFirst()) {
            guard try kind.key(pair.0).lexicographicallyPrecedes(kind.key(pair.1)) else {
                throw HFSError.invalid("unsorted leaf chain")
            }
        }
        var bitmap = try reader.data(248, 256)
        var map = Int(try reader.u32(0))
        var previousMap = 0
        while map != 0 {
            guard map > 0, map < total, used.insert(map).inserted else {
                throw HFSError.invalid("invalid B-tree allocation-map chain")
            }
            let base = map * 512
            guard try reader.u8(base + 8) == 2, try reader.u8(base + 9) == 0, try reader.u16(base + 10) == 1,
                  try reader.u32(base + 4) == previousMap else {
                throw HFSError.invalid("invalid B-tree map node")
            }
            let start = Int(try reader.u16(base + 510))
            let end = Int(try reader.u16(base + 508))
            guard start == 14, end == 508 else { throw HFSError.invalid("invalid B-tree map bounds") }
            bitmap.append(try reader.data(base + start, end - start))
            previousMap = map
            map = Int(try reader.u32(base))
        }
        guard bitmap.count * 8 >= total, try reader.u32(40) == total - used.count else {
            throw HFSError.invalid("B-tree free-node count disagrees with map")
        }
        for id in 0..<total {
            guard (bitmap[id / 8] & UInt8(0x80 >> (id % 8)) != 0) == used.contains(id) else {
                throw HFSError.invalid("unaccounted or bitmap-free B-tree node")
            }
        }
    }
}
