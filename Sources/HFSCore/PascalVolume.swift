import Foundation

public enum PascalError: Error, CustomStringConvertible, Sendable {
    case invalid(String)

    public var description: String {
        switch self {
        case .invalid(let detail): "Invalid Pascal filesystem: \(detail)"
        }
    }
}

public struct PascalVolume: ReadOnlyDiskVolume {
    public let name: String
    public let entries: [ReadOnlyEntry]
    public var formatDescription: String { "Pascal filesystem" }
    private let sectors: Data
    private let ranges: [Int: Range<Int>]

    private static let directoryOffset = 2 * 512
    private static let entrySize = 26

    private static func word(_ data: Data, _ offset: Int, littleEndian: Bool) -> Int {
        let a = Int(data[offset]), b = Int(data[offset + 1])
        return littleEndian ? a | b << 8 : a << 8 | b
    }

    private static func byteOrder(_ sectors: Data) -> Bool? {
        guard sectors.count >= 6 * 512 else { return nil }
        let offset = directoryOffset
        for little in [false, true] {
            if word(sectors, offset, littleEndian: little) == 0,
               word(sectors, offset + 2, littleEndian: little) == 6,
               word(sectors, offset + 4, littleEndian: little) == 0,
               (1...7).contains(Int(sectors[offset + 6])) {
                return little
            }
        }
        return nil
    }

    public static func recognizes(_ data: Data) -> Bool {
        guard let image = try? DiskImage(data: data) else { return false }
        return byteOrder(image.sectors) != nil
    }

    public init(data: Data) throws {
        let image = try DiskImage(data: data)
        let sectors = image.sectors
        guard let little = Self.byteOrder(sectors) else {
            throw PascalError.invalid("missing supported volume directory")
        }
        let base = Self.directoryOffset
        func word(_ offset: Int) -> Int { Self.word(sectors, offset, littleEndian: little) }
        func name(_ offset: Int, maximum: Int) throws -> String {
            let count = Int(sectors[offset])
            guard count > 0, count <= maximum else { throw PascalError.invalid("invalid name length") }
            let bytes = sectors.subdata(in: (offset + 1)..<(offset + 1 + count))
            guard !bytes.contains(where: { $0 < 32 || $0 == 127 }),
                  let value = String(data: bytes, encoding: .macOSRoman) else {
                throw PascalError.invalid("invalid name")
            }
            return value
        }
        let blocks = word(base + 14)
        let count = word(base + 16)
        let capacity = (4 * 512) / Self.entrySize - 1
        guard blocks == sectors.count / 512, sectors.count % 512 == 0,
              count <= capacity else { throw PascalError.invalid("invalid directory geometry") }
        let volumeName = try name(base + 6, maximum: 7)
        var entries: [ReadOnlyEntry] = []
        var ranges: [Int: Range<Int>] = [:]
        var occupied: [Range<Int>] = []
        for index in 0..<count {
            let offset = base + (index + 1) * Self.entrySize
            let start = word(offset), end = word(offset + 2)
            let kind = word(offset + 4)
            let lastBytes = word(offset + 22)
            let fileName = try name(offset + 6, maximum: 15)
            guard (0...7).contains(kind & 0x7fff), start >= 6, end >= start, end <= blocks,
                  (start == end ? lastBytes == 0 || lastBytes == 512 : (1...512).contains(lastBytes)) else {
                throw PascalError.invalid("invalid extent or size for \(fileName)")
            }
            let blocksRange = start..<end
            guard !occupied.contains(where: { $0.overlaps(blocksRange) }) else {
                throw PascalError.invalid("overlapping file extents")
            }
            occupied.append(blocksRange)
            let size = start == end ? 0 : (end - start - 1) * 512 + lastBytes
            let id = index + 1
            entries.append(ReadOnlyEntry(id: id, parentID: 0, name: fileName,
                                         isDirectory: false, size: size, fileID: nil))
            ranges[id] = (start * 512)..<(start * 512 + size)
        }
        self.name = volumeName
        self.entries = entries
        self.ranges = ranges
        self.sectors = sectors
    }

    public func data(for entry: ReadOnlyEntry) throws -> Data {
        guard let range = ranges[entry.id] else { throw PascalError.invalid("file is not in this volume") }
        return sectors.subdata(in: range)
    }
}
