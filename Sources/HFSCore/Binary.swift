import Foundation

public enum HFSError: Error, CustomStringConvertible, Sendable {
    case invalid(String)
    case unsupported(String)
    case notFound(UInt32)

    public var description: String {
        switch self {
        case .invalid(let detail): "Invalid HFS image: \(detail)"
        case .unsupported(let detail): "Unsupported: \(detail)"
        case .notFound(let id): "Catalog ID \(id) not found"
        }
    }
}

struct Binary {
    let bytes: Data

    func range(_ offset: Int, _ count: Int) throws -> Range<Int> {
        guard offset >= 0, count >= 0, offset <= bytes.count, count <= bytes.count - offset else {
            throw HFSError.invalid("structure exceeds image bounds")
        }
        return offset..<(offset + count)
    }

    func u8(_ offset: Int) throws -> UInt8 {
        bytes[try range(offset, 1).lowerBound]
    }

    func u16(_ offset: Int) throws -> UInt16 {
        let r = try range(offset, 2)
        return UInt16(bytes[r.lowerBound]) << 8 | UInt16(bytes[r.lowerBound + 1])
    }

    func u32(_ offset: Int) throws -> UInt32 {
        UInt32(try u16(offset)) << 16 | UInt32(try u16(offset + 2))
    }

    func data(_ offset: Int, _ count: Int) throws -> Data {
        bytes.subdata(in: try range(offset, count))
    }

    func name(_ offset: Int, maximum: Int) throws -> String {
        let count = Int(try u8(offset))
        guard count <= maximum else { throw HFSError.invalid("Pascal name is too long") }
        let data = try data(offset + 1, count)
        guard let name = String(data: data, encoding: .macOSRoman) else {
            throw HFSError.unsupported("name is not Mac Roman")
        }
        guard !data.contains(0), !name.contains(":") else {
            throw HFSError.invalid("invalid HFS name")
        }
        return name
    }
}

extension Data {
    mutating func put32(_ value: UInt32, at offset: Int) {
        for index in 0..<4 {
            self[offset + index] = UInt8(truncatingIfNeeded: value >> (24 - index * 8))
        }
    }
}
