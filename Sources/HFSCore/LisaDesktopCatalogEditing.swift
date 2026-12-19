import Foundation

extension LisaDesktopCatalog {
    private struct EditableRecord {
        let data: Data
        let parent: Int32
        let id: Int32
        let kind: Int16
        let name: [UInt8]

        init(_ data: Data) throws {
            let binary = Binary(bytes: data)
            guard data.count >= 56 else { throw LisaError.invalid("short Office Desktop record") }
            let count = Int(Int16(bitPattern: try binary.u16(4)))
            let offset = Int(Int16(bitPattern: try binary.u16(6)))
            guard count > 0, offset >= 56, offset <= data.count, count <= data.count - offset else {
                throw LisaError.invalid("invalid Office Desktop name")
            }
            let bytes = Array(try binary.data(offset, count))
            guard bytes.allSatisfy({
                $0 == 0x20 || (0x30...0x39).contains($0) ||
                    (0x41...0x5a).contains($0) || (0x61...0x7a).contains($0)
            }) else {
                throw LisaError.unsupported("editing Office Desktop catalogs with unsupported name characters")
            }
            self.data = data
            parent = Int32(bitPattern: try binary.u32(0))
            id = Int32(bitPattern: try binary.u32(8))
            kind = Int16(bitPattern: try binary.u16(12))
            name = bytes.map { (0x61...0x7a).contains($0) ? $0 - 0x20 : $0 }
        }

        static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
            if lhs.parent != rhs.parent { return lhs.parent < rhs.parent }
            if lhs.name != rhs.name { return lhs.name.lexicographicallyPrecedes(rhs.name) }
            return lhs.id < rhs.id
        }
    }

    private struct EditableLeaf {
        let offset: Int
        let size: Int
        let records: [EditableRecord]
    }

    private static func editableLeaf(_ data: Data) throws -> EditableLeaf {
        _ = try read(data)
        let binary = Binary(bytes: data)
        guard try binary.u16(32) == 1 else {
            throw LisaError.unsupported("editing multi-level Office Desktop catalogs")
        }
        let root = Int(Int32(bitPattern: try binary.u32(34)))
        let size = Int(try binary.u16(20))
        guard root >= 0, root <= data.count, size <= data.count - root else {
            throw LisaError.invalid("invalid Office Desktop leaf")
        }
        let descriptor = root + size - 12
        guard try binary.u16(descriptor + 2) == 0x9999,
              try binary.u32(descriptor + 4) == UInt32.max,
              try binary.u32(descriptor + 8) == UInt32.max else {
            throw LisaError.unsupported("editing linked Office Desktop leaf pages")
        }
        let count = Int(try binary.u16(descriptor))
        var records: [EditableRecord] = []
        for index in 0..<count {
            let start = Int(try binary.u16(descriptor - 2 - index * 2))
            let end = Int(try binary.u16(descriptor - 4 - index * 2))
            guard end >= start, end <= size - 12 - (count + 1) * 2 else {
                throw LisaError.invalid("invalid Office Desktop record offsets")
            }
            records.append(try EditableRecord(binary.data(root + start, end - start)))
        }
        guard zip(records, records.dropFirst()).allSatisfy({ EditableRecord.precedes($0, $1) }) else {
            throw LisaError.unsupported("Office Desktop catalog ordering cannot be safely edited")
        }
        guard Set(records.map(\.id)).count == records.count,
              records.allSatisfy({ $0.id > 0 }) else {
            throw LisaError.invalid("duplicate or invalid Office Desktop object ID")
        }
        return EditableLeaf(offset: root, size: size, records: records)
    }

    private static func writingLeaf(_ leaf: EditableLeaf, records: [EditableRecord],
                                    in data: Data, nextTicket: UInt32?) throws -> Data {
        let used = records.reduce(0) { $0 + $1.data.count }
        guard records.count <= Int(UInt16.max),
              used <= leaf.size - 12 - (records.count + 1) * 2 else {
            throw LisaError.unsupported("Office Desktop catalog page is full")
        }
        var result = data
        let descriptor = leaf.offset + leaf.size - 12
        result.replaceSubrange(leaf.offset..<descriptor, with: Data(repeating: 0, count: leaf.size - 12))
        var position = 0
        for (index, record) in records.enumerated() {
            result.replaceSubrange((leaf.offset + position)..<(leaf.offset + position + record.data.count),
                                   with: record.data)
            result.put16(UInt16(position), at: descriptor - 2 - index * 2)
            position += record.data.count
        }
        result.put16(UInt16(position), at: descriptor - 2 - records.count * 2)
        result.put16(UInt16(records.count), at: descriptor)
        result.put32(UInt32(records.count), at: 16)
        let version = try Binary(bytes: data).u16(4)
        result.put16(version &+ 1, at: 4)
        if let nextTicket { result.put32(nextTicket, at: 52) }
        _ = try read(result)
        return result
    }

    static func insertingDocument(_ record: Data, into data: Data, parentID: Int32) throws -> (Data, Int32) {
        let leaf = try editableLeaf(data)
        let original = try EditableRecord(record)
        guard original.kind == 4 || original.kind == 5 else {
            throw LisaError.unsupported("only Office documents and stationery can be copied")
        }
        guard let parent = leaf.records.first(where: { $0.id == parentID }) else {
            throw LisaError.invalid("destination Office Desktop container is missing")
        }
        guard [2, 3, 6, 9, 12, 13, 14, 15, 16, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 36]
            .contains(Int(parent.kind)) else {
            throw LisaError.unsupported("destination Office Desktop object is not a container")
        }
        let ticket = try Binary(bytes: data).u32(52)
        guard ticket > 100, ticket < UInt32(Int32.max),
              !leaf.records.contains(where: { $0.id == Int32(ticket) }) else {
            throw LisaError.unsupported("Office Desktop next object ID is invalid or already in use")
        }
        var bytes = record
        bytes.put32(UInt32(bitPattern: parentID), at: 0)
        bytes.put32(ticket, at: 8)
        let inserted = try EditableRecord(bytes)
        var records = leaf.records
        let index = records.firstIndex(where: { EditableRecord.precedes(inserted, $0) }) ?? records.count
        records.insert(inserted, at: index)
        return (try writingLeaf(leaf, records: records, in: data, nextTicket: ticket + 1), Int32(ticket))
    }

    static func deletingDocument(id: Int32, from data: Data) throws -> Data {
        let leaf = try editableLeaf(data)
        guard let record = leaf.records.first(where: { $0.id == id }) else {
            throw LisaError.invalid("Office Desktop object is missing")
        }
        guard record.kind == 4 || record.kind == 5,
              !leaf.records.contains(where: { $0.parent == id }) else {
            throw LisaError.unsupported("only childless Office documents and stationery can be deleted")
        }
        return try writingLeaf(leaf, records: leaf.records.filter { $0.id != id },
                               in: data, nextTicket: nil)
    }

    static func documentRecord(id: Int32, from data: Data) throws -> Data {
        let leaf = try editableLeaf(data)
        guard let record = leaf.records.first(where: { $0.id == id }),
              record.kind == 4 || record.kind == 5,
              !leaf.records.contains(where: { $0.parent == id }) else {
            throw LisaError.unsupported("only childless Office documents and stationery can be copied")
        }
        return record.data
    }
}
