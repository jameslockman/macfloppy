import Foundation

public enum PascalError: Error, CustomStringConvertible, Sendable {
    case invalid(String)

    public var description: String {
        switch self {
        case .invalid(let detail): "Invalid Pascal filesystem: \(detail)"
        }
    }
}

public struct PascalFileItem: Sendable {
    public let name: String
    public let data: Data

    public init(name: String, data: Data) {
        self.name = name
        self.data = data
    }
}

public enum PascalFloppyCapacity: Int, Sendable {
    case singleSided400K = 409_600
    case doubleSided800K = 819_200
}

public struct PascalVolume: ReadOnlyDiskVolume {
    public let name: String
    public let entries: [ReadOnlyEntry]
    public var formatDescription: String { "Pascal filesystem" }
    public var supportsEditing: Bool { image.supportsForkReplacement }
    private let sectors: Data
    private let image: DiskImage
    private let littleEndian: Bool
    private let ranges: [Int: Range<Int>]
    private let records: [PascalRecord]

    private static let directoryOffset = 2 * 512
    private static let entrySize = 26
    private static let maximumEntries = (4 * 512) / entrySize - 1

    private struct PascalRecord: Sendable {
        let start: Int
        let end: Int
    }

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

    public static func blankImage(
        name: String,
        capacity: PascalFloppyCapacity = .singleSided400K
    ) throws -> Data {
        guard let nameData = name.data(using: .macOSRoman),
              !nameData.isEmpty, nameData.count <= 7,
              !nameData.contains(where: { $0 < 32 || $0 == 127 }) else {
            throw PascalError.invalid("Pascal volume name must be 1 to 7 printable Mac Roman bytes")
        }

        var image = Data(repeating: 0, count: capacity.rawValue)
        let directory = directoryOffset
        putWord(0, into: &image, at: directory, littleEndian: false)
        putWord(6, into: &image, at: directory + 2, littleEndian: false)
        image[directory + 6] = UInt8(nameData.count)
        image.replaceSubrange((directory + 7)..<(directory + 7 + nameData.count), with: nameData)
        putWord(capacity.rawValue / 512, into: &image, at: directory + 14, littleEndian: false)

        let volume = try PascalVolume(data: image)
        guard volume.name == name, volume.entries.isEmpty, volume.supportsEditing else {
            throw PascalError.invalid("blank image verification failed")
        }
        return image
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
        let capacity = Self.maximumEntries
        guard blocks == sectors.count / 512, sectors.count % 512 == 0,
              count <= capacity else { throw PascalError.invalid("invalid directory geometry") }
        let volumeName = try name(base + 6, maximum: 7)
        var entries: [ReadOnlyEntry] = []
        var ranges: [Int: Range<Int>] = [:]
        var records: [PascalRecord] = []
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
            records.append(PascalRecord(start: start, end: end))
        }
        self.name = volumeName
        self.entries = entries
        self.ranges = ranges
        self.sectors = sectors
        self.image = image
        self.littleEndian = little
        self.records = records
    }

    public func data(for entry: ReadOnlyEntry) throws -> Data {
        guard let range = ranges[entry.id] else { throw PascalError.invalid("file is not in this volume") }
        return sectors.subdata(in: range)
    }

    public func copiedItems(ids: [Int]) throws -> [HFSCopiedItem] {
        guard !ids.isEmpty, Set(ids).count == ids.count else {
            throw PascalError.invalid("choose distinct files to copy")
        }
        let timestamp = Date()
        return try ids.map { id in
            guard let entry = entries.first(where: { $0.id == id }) else {
                throw PascalError.invalid("file is not in this volume")
            }
            return HFSCopiedItem(name: entry.name, isDirectory: false, isLocked: false,
                                 finderInfo: Data(repeating: 0, count: 32),
                                 createdAt: timestamp, modifiedAt: timestamp,
                                 data: try data(for: entry), resource: Data(), children: [])
        }
    }

    public func addingCopiedItems(_ items: [HFSCopiedItem]) throws -> Data {
        guard !items.isEmpty else { throw PascalError.invalid("no files to paste") }
        let files = try items.map { item -> PascalFileItem in
            guard !item.isDirectory, item.resource.isEmpty, item.children.isEmpty else {
                throw PascalError.invalid("Pascal volumes support flat files without resource forks")
            }
            return PascalFileItem(name: item.name, data: item.data)
        }
        return try addingFiles(files)
    }

    public func addingFiles(_ files: [PascalFileItem]) throws -> Data {
        guard supportsEditing else {
            throw PascalError.invalid("tagged Pascal images remain read-only because sector tags cannot be safely rebuilt")
        }
        guard !files.isEmpty else { throw PascalError.invalid("no files to add") }
        guard records.count + files.count <= Self.maximumEntries else {
            throw PascalError.invalid("Pascal directory is full")
        }

        let blockCount = sectors.count / 512
        var occupied = Array(repeating: false, count: blockCount)
        for block in 0..<6 { occupied[block] = true }
        for record in records where record.start < record.end {
            for block in record.start..<record.end { occupied[block] = true }
        }

        var replacement = sectors
        var names = Set(entries.map { $0.name.uppercased() })
        var newRecords: [(name: String, data: Data, blocks: Range<Int>)] = []
        for file in files {
            let name = try Self.uniqueName(file.name, existing: &names)
            let blockLength = (file.data.count + 511) / 512
            guard blockLength <= blockCount - 6 else {
                throw PascalError.invalid("file exceeds Pascal disk capacity: \(name)")
            }
            let allocated = try Self.allocate(blockLength, in: occupied)
            if blockLength > 0 {
                for block in allocated { occupied[block] = true }
                var padded = Data(repeating: 0, count: blockLength * 512)
                padded.replaceSubrange(0..<file.data.count, with: file.data)
                replacement.replaceSubrange((allocated.lowerBound * 512)..<(allocated.upperBound * 512),
                                            with: padded)
            }
            newRecords.append((name, file.data, allocated))
        }

        for (index, record) in newRecords.enumerated() {
            let offset = Self.directoryOffset + (records.count + index + 1) * Self.entrySize
            let encodedName = try Self.encodedName(record.name)
            replacement.replaceSubrange(offset..<(offset + Self.entrySize),
                                        with: Data(repeating: 0, count: Self.entrySize))
            Self.putWord(record.blocks.lowerBound, into: &replacement, at: offset, littleEndian: littleEndian)
            Self.putWord(record.blocks.upperBound, into: &replacement, at: offset + 2, littleEndian: littleEndian)
            Self.putWord(0, into: &replacement, at: offset + 4, littleEndian: littleEndian)
            replacement[offset + 6] = UInt8(encodedName.count)
            replacement.replaceSubrange((offset + 7)..<(offset + 7 + encodedName.count), with: encodedName)
            let lastBytes = record.data.isEmpty ? 0 : (record.data.count - 1) % 512 + 1
            Self.putWord(lastBytes, into: &replacement, at: offset + 22, littleEndian: littleEndian)
        }

        Self.putWord(records.count + newRecords.count, into: &replacement,
                     at: Self.directoryOffset + 16, littleEndian: littleEndian)
        return try image.replacingSectors(with: replacement)
    }

    private static func allocate(_ count: Int, in occupied: [Bool]) throws -> Range<Int> {
        guard count > 0 else { return 6..<6 }
        var start = 6
        while start + count <= occupied.count {
            if occupied[start..<(start + count)].allSatisfy({ !$0 }) {
                return start..<(start + count)
            }
            start += 1
        }
        throw PascalError.invalid("not enough contiguous free space for the imported files")
    }

    private static func uniqueName(_ requested: String, existing: inout Set<String>) throws -> String {
        _ = try encodedName(requested)
        if existing.insert(requested.uppercased()).inserted { return requested }
        var suffixNumber = 1
        while suffixNumber < Int.max {
            let suffix = suffixNumber == 1 ? " copy" : " copy \(suffixNumber)"
            var prefix = requested
            while prefix.isEmpty || (try? encodedName(prefix + suffix)) == nil {
                guard !prefix.isEmpty else { throw PascalError.invalid("cannot create a unique Pascal filename") }
                prefix.removeLast()
            }
            let candidate = prefix + suffix
            if existing.insert(candidate.uppercased()).inserted { return candidate }
            suffixNumber += 1
        }
        throw PascalError.invalid("cannot create a unique Pascal filename")
    }

    private static func encodedName(_ name: String) throws -> Data {
        guard let bytes = name.data(using: .macOSRoman), (1...15).contains(bytes.count),
              !bytes.contains(where: { $0 < 32 || $0 == 127 }) else {
            throw PascalError.invalid("Pascal filenames must be 1-15 MacRoman bytes without control characters")
        }
        return bytes
    }

    private static func putWord(_ value: Int, into data: inout Data, at offset: Int, littleEndian: Bool) {
        data[offset] = UInt8(littleEndian ? value & 255 : (value >> 8) & 255)
        data[offset + 1] = UInt8(littleEndian ? (value >> 8) & 255 : value & 255)
    }
}
