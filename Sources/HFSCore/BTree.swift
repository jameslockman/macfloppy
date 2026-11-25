import Foundation

struct BTree {
    struct Record {
        let offset: Int
        let bytes: Data
    }

    let records: [Record]

    init(data: Data) throws {
        let reader = Binary(bytes: data)
        guard data.count >= 512, try reader.u8(8) == 1, try reader.u16(10) == 3,
              try reader.u16(510) == 14, try reader.u16(32) == 512 else {
            throw HFSError.invalid("invalid classic HFS B-tree header")
        }
        let nodeCount = Int(try reader.u32(36))
        let leafCount = Int(try reader.u32(20))
        let first = Int(try reader.u32(24))
        let last = Int(try reader.u32(28))
        guard nodeCount > 0, nodeCount <= data.count / 512,
              leafCount <= data.count / 2 else {
            throw HFSError.invalid("invalid B-tree size")
        }
        if leafCount == 0 {
            guard first == 0, last == 0 else { throw HFSError.invalid("nonempty leaf chain") }
            records = []
            return
        }
        var result: [Record] = []
        var visited = Set<Int>()
        var node = first
        var previous = 0
        while node != 0 {
            guard node > 0, node < nodeCount, visited.insert(node).inserted else {
                throw HFSError.invalid("B-tree leaf chain is out of bounds or cyclic")
            }
            let base = node * 512
            guard try reader.u8(base + 8) == 255, try reader.u8(base + 9) == 1,
                  try reader.u32(base + 4) == UInt32(previous) else {
                throw HFSError.invalid("invalid leaf descriptor")
            }
            let count = Int(try reader.u16(base + 10))
            guard count > 0, count <= 248 else { throw HFSError.invalid("invalid leaf record count") }
            let tableStart = 512 - (count + 1) * 2
            var start = Int(try reader.u16(base + 510))
            guard start == 14 else { throw HFSError.invalid("invalid first record offset") }
            for index in 0..<count {
                let end = Int(try reader.u16(base + 512 - (index + 2) * 2))
                guard start < end, end <= tableStart, start % 2 == 0, end % 2 == 0 else {
                    throw HFSError.invalid("invalid leaf record boundaries")
                }
                result.append(Record(offset: base + start, bytes: try reader.data(base + start, end - start)))
                start = end
            }
            previous = node
            node = Int(try reader.u32(base))
            guard result.count <= leafCount else { throw HFSError.invalid("excess leaf records") }
        }
        guard previous == last, result.count == leafCount else {
            throw HFSError.invalid("incomplete B-tree leaf chain")
        }
        records = result
    }
}
