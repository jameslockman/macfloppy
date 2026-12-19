import Foundation

public enum LisaError: Error, CustomStringConvertible, Sendable {
    case invalid(String)
    case unsupported(String)

    public var description: String {
        switch self {
        case .invalid(let detail): "Invalid Lisa image: \(detail)"
        case .unsupported(let detail): "Unsupported Lisa image: \(detail)"
        }
    }
}

public struct ReadOnlyEntry: Sendable, Identifiable {
    public let id: Int
    public let parentID: Int
    public let name: String
    public let isDirectory: Bool
    public let size: Int
    public let isExtractable: Bool
    public let typeDescription: String?
    let fileID: Int?

    init(id: Int, parentID: Int, name: String, isDirectory: Bool, size: Int,
         isExtractable: Bool = true, typeDescription: String? = nil, fileID: Int?) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.isExtractable = isExtractable
        self.typeDescription = typeDescription
        self.fileID = fileID
    }
}

public typealias LisaEntry = ReadOnlyEntry

public protocol ReadOnlyDiskVolume: Sendable {
    var name: String { get }
    var formatDescription: String { get }
    var entries: [ReadOnlyEntry] { get }
    var warnings: [String] { get }
    func data(for entry: ReadOnlyEntry) throws -> Data
}

public extension ReadOnlyDiskVolume {
    var warnings: [String] { [] }
}

public struct LisaVolume: ReadOnlyDiskVolume {
    public let name: String
    public let version: Int
    public var formatDescription: String { "Lisa OS \(version)" }
    public let entries: [LisaEntry]
    public let warnings: [String]
    private let image: DiskImage
    private let base: Int
    private let sfiles: [LisaFile]
    private let mapOffset: Int
    private let oldFileMap: Bool
    private let tagIndex: [UInt32: [Int]]

    private static func twiggyBases(_ image: DiskImage) throws -> [Int] {
        guard image.format == .diskCopy42, image.sectors.count == 871_424,
              image.tags.count == 20_424 else { return [] }
        let tags = Binary(bytes: image.tags)
        let sectors = Binary(bytes: image.sectors)
        var matches: [Int] = []
        for block in 0..<(image.sectors.count / 512) {
            if try tags.u16(block * 12 + 4) == 1,
               try tags.u16(block * 12 + 6) == 0,
               try sectors.u16(block * 512) == 14,
               try sectors.u16(block * 512 + 126) == 512 {
                matches.append(block)
            }
        }
        return matches
    }

    public static func recognizes(_ data: Data) -> Bool {
        let reader = Binary(bytes: data)
        if data.count >= 84, (try? reader.u8(80)) == 0x54,
           let image = try? DiskImage(data: data),
           let bases = try? twiggyBases(image), !bases.isEmpty { return true }
        guard data.count >= 84 + 512,
              (try? reader.u16(82)) == 0x0100,
              (try? reader.u16(84 + 4)) == 0xaaaa,
              let block = try? reader.u16(84 + 14),
              let version = try? reader.u16(84 + Int(block) * 512) else { return false }
        return version == 15 || version == 17
    }

    public init(data: Data) throws {
        let image = try DiskImage(data: data)
        let disk = Binary(bytes: image.sectors)
        let base: Int
        if image.sectors.count == 871_424 {
            let bases = try Self.twiggyBases(image)
            guard bases.count == 1, let found = bases.first else {
                throw LisaError.invalid("missing or ambiguous Twiggy volume header")
            }
            base = found
        } else {
            guard image.format == .diskCopy42, image.sectors.count == 409_600,
                  image.tags.count == image.sectors.count / 512 * 12,
                  try disk.u16(4) == 0xaaaa else {
                throw LisaError.unsupported("not a supported tagged Lisa floppy image")
            }
            base = Int(try disk.u16(14))
        }
        let mddf = try disk.data(base * 512, 512)
        let header = Binary(bytes: mddf)
        let rawVersion = try header.u16(0)
        guard (rawVersion == 14 && image.sectors.count == 871_424) ||
              ((rawVersion == 15 || rawVersion == 17) && image.sectors.count == 409_600),
              try header.u16(126) == 512 else {
            throw LisaError.unsupported("unsupported Lisa filesystem version or disk geometry")
        }
        let nameLength = Int(try header.u8(12))
        guard nameLength > 0, nameLength <= 32,
              let name = String(data: try header.data(13, nameLength), encoding: .macOSRoman) else {
            throw LisaError.invalid("invalid Lisa volume name")
        }
        let start = Int(try header.u32(148))
        let packing = Int(try header.u16(152))
        let blocks = Int(try header.u16(154))
        let maxFiles = Int(try header.u16(160))
        let oldFileMap = rawVersion == 14
        let mapOffset = oldFileMap ? 0 : Int(try header.u16(276))
        guard packing > 0, packing <= 512 / 14, maxFiles > 0,
              blocks > 0, maxFiles <= packing * blocks, mapOffset <= 512 - 8 else {
            throw LisaError.invalid("invalid Lisa file table geometry")
        }
        if oldFileMap {
            guard try header.u16(172) == 1 else {
                throw LisaError.unsupported("unsupported Lisa 1 file leader map location")
            }
        }
        var tagIndex: [UInt32: [Int]] = [:]
        if oldFileMap {
            let tags = Binary(bytes: image.tags)
            for block in 0..<(image.sectors.count / 512) {
                let id = try tags.u16(block * 12 + 4)
                guard id != 0 else { continue }
                let index = try tags.u16(block * 12 + 6)
                let key = UInt32(id) << 16 | UInt32(index)
                tagIndex[key, default: []].append(block)
            }
        }
        var files: [LisaFile] = []
        for id in 0..<maxFiles {
            let tablePage = id / packing
            let block: Int
            if oldFileMap {
                let key = UInt32(3) << 16 | UInt32(tablePage)
                guard let matches = tagIndex[key], matches.count == 1, let found = matches.first else {
                    throw LisaError.invalid("missing or ambiguous Lisa 1 file table page \(tablePage)")
                }
                let tags = Binary(bytes: image.tags)
                let previous = tablePage == 0 ? 0x7ff : start + tablePage - 1
                let next = tablePage + 1 == blocks ? 0x7ff : start + tablePage + 1
                guard try Int(tags.u16(found * 12 + 10) & 0x7ff) == previous,
                      try Int(tags.u16(found * 12 + 8) & 0x7ff) == next else {
                    throw LisaError.invalid("Lisa 1 file table page \(tablePage) has invalid links")
                }
                block = found
            } else {
                block = base + start + tablePage
            }
            let offset = block * 512 + (id % packing) * 14
            files.append(LisaFile(hint: Int(try disk.u32(offset)), size: Int(try disk.u32(offset + 8))))
        }
        let reader = LisaReader(image: image, base: base, files: files, mapOffset: mapOffset,
                                oldFileMap: oldFileMap, tagIndex: tagIndex)
        let depth = Int(try header.u16(306))
        guard rawVersion != 17 || (depth > 0 && depth <= 16) else {
            throw LisaError.invalid("invalid Lisa catalog depth")
        }
        let records = rawVersion != 17
            ? try reader.flatCatalog()
            : try reader.treeCatalog(root: Int(header.u32(302)), depth: depth)
        var directoryIDs: [Int: Int] = [0: 0]
        for (index, record) in records.enumerated() where record.kind == 1 {
            guard directoryIDs.updateValue(index + 1, forKey: record.object) == nil else {
                throw LisaError.invalid("duplicate Lisa directory ID")
            }
        }
        var entries: [LisaEntry] = []
        var warnings: [String] = []
        for (index, record) in records.enumerated() {
            guard let parent = directoryIDs[record.parent] else {
                throw LisaError.invalid("Lisa directory parent is missing")
            }
            let isDirectory = record.kind == 1
            if oldFileMap && (record.kind == 4 || record.kind == 5) {
                warnings.append("Omitted unsupported Lisa special object: \(record.name)")
                continue
            }
            guard isDirectory || record.kind == 3 else {
                throw LisaError.unsupported("Lisa catalog contains unsupported link or special object")
            }
            guard isDirectory || files.indices.contains(record.object) else {
                throw LisaError.invalid("Lisa file ID is out of bounds")
            }
            entries.append(LisaEntry(id: index + 1, parentID: parent, name: record.name,
                                     isDirectory: isDirectory,
                                     size: isDirectory ? 0 : files[record.object].size,
                                     fileID: isDirectory ? nil : record.object))
        }
        let parents = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.parentID) })
        for entry in entries {
            var ancestor = entry.id
            var seen = Set<Int>()
            while ancestor != 0 {
                guard seen.insert(ancestor).inserted, let parent = parents[ancestor] else {
                    throw LisaError.invalid("cyclic Lisa directory hierarchy")
                }
                ancestor = parent
            }
        }
        self.image = image
        self.base = base
        self.sfiles = files
        self.mapOffset = mapOffset
        self.oldFileMap = oldFileMap
        self.tagIndex = tagIndex
        self.name = name
        self.version = rawVersion == 14 ? 1 : (rawVersion == 15 ? 2 : 3)
        self.entries = entries
        self.warnings = warnings
    }

    public func data(for entry: LisaEntry) throws -> Data {
        guard let actual = entries.first(where: { $0.id == entry.id }),
              let id = actual.fileID else {
            throw LisaError.unsupported("Lisa directories have no file data")
        }
        return try LisaReader(image: image, base: base, files: sfiles, mapOffset: mapOffset,
                              oldFileMap: oldFileMap, tagIndex: tagIndex).file(id)
    }

    func replacingFileData(_ replacement: Data, for entry: LisaEntry) throws -> Data {
        guard !oldFileMap else {
            throw LisaError.unsupported("replacing Lisa 1 file data")
        }
        guard let actual = entries.first(where: { $0.id == entry.id }),
              let id = actual.fileID, replacement.count == actual.size, actual.size > 0 else {
            throw LisaError.unsupported("Lisa file replacement requires an existing nonempty file of the same size")
        }
        let reader = LisaReader(image: image, base: base, files: sfiles, mapOffset: mapOffset,
                                oldFileMap: oldFileMap, tagIndex: tagIndex)
        _ = try reader.file(id)
        let hint = sfiles[id].hint
        let tags = Binary(bytes: image.tags)
        guard id <= Int(Int16.max), hint > 0, hint < image.sectors.count / 512 - base,
              try tags.u16((base + hint) * 12 + 4) == UInt16(bitPattern: -Int16(id)),
              try tags.u16((base + hint) * 12 + 6) == 0 else {
            throw LisaError.invalid("Lisa file hint label does not match the file")
        }
        let leader = Binary(bytes: try reader.page(hint))
        let count = Int(try leader.u16(mapOffset + 6))
        var sectorData = image.sectors
        var position = 0
        for index in 0..<count {
            let start = Int(try leader.u32(mapOffset + 8 + index * 6))
            let length = Int(try leader.u16(mapOffset + 12 + index * 6))
            for block in start..<(start + length) where position < replacement.count {
                let size = min(512, replacement.count - position)
                let offset = (base + block) * 512
                sectorData.replaceSubrange(offset..<(offset + size),
                                           with: replacement[position..<(position + size)])
                position += size
            }
        }
        guard position == replacement.count else {
            throw LisaError.invalid("Lisa file extent map does not cover replacement data")
        }
        return try image.replacingTaggedSectors(with: sectorData, tags: image.tags)
    }
}

private struct LisaFile: Sendable {
    let hint: Int
    let size: Int
}

private struct LisaRecord {
    let parent: Int
    let object: Int
    let kind: Int
    let name: String
}

private struct LisaReader {
    let image: DiskImage
    let base: Int
    let files: [LisaFile]
    let mapOffset: Int
    let oldFileMap: Bool
    let tagIndex: [UInt32: [Int]]

    func taggedBlock(id: UInt16, index: Int, previous: Int, next: Int, allowEnd: Bool = false) throws -> Int {
        guard index <= Int(UInt16.max) else { throw LisaError.invalid("Lisa page index is out of bounds") }
        let key = UInt32(id) << 16 | UInt32(index)
        let tags = Binary(bytes: image.tags)
        let matches = try (tagIndex[key] ?? []).filter { block in
            let tag = block * 12
            let prev = Int(try tags.u16(tag + 10) & 0x7ff)
            let forward = Int(try tags.u16(tag + 8) & 0x7ff)
            return prev == previous && (forward == next || (allowEnd && forward == 0x7ff))
        }
        guard matches.count == 1, let block = matches.first else {
            throw LisaError.invalid("Lisa file \(id) page \(index) has missing or ambiguous sector labels")
        }
        return block
    }

    func page(_ address: Int) throws -> Data {
        guard address >= 0, base + address < image.sectors.count / 512 else {
            throw LisaError.invalid("Lisa page address is out of bounds")
        }
        return try Binary(bytes: image.sectors).data((base + address) * 512, 512)
    }

    func nextPage(_ address: Int) throws -> Int? {
        guard address >= 0, base + address < image.sectors.count / 512 else {
            throw LisaError.invalid("Lisa page link is out of bounds")
        }
        let value = try Binary(bytes: image.tags).u16((base + address) * 12 + 8) & 0x07ff
        return value == 0x07ff ? nil : Int(value)
    }

    func file(_ id: Int) throws -> Data {
        guard files.indices.contains(id) else { throw LisaError.invalid("invalid Lisa file ID") }
        let file = files[id]
        if file.size == 0 { return Data() }
        guard file.size <= image.sectors.count, file.hint > 0 else {
            throw LisaError.invalid("invalid Lisa file size or leader")
        }
        let leader: Binary
        if oldFileMap {
            let tags = Binary(bytes: image.tags)
            guard id <= Int(Int16.max) else { throw LisaError.invalid("invalid Lisa file ID") }
            let fileID = UInt16(bitPattern: -Int16(id))
            let key = UInt32(fileID) << 16 | 1
            let secondPages = tagIndex[key] ?? []
            guard secondPages.count == 1, let second = secondPages.first,
                  try tags.u16(second * 12 + 10) & 0x07ff == file.hint,
                  try tags.u16(second * 12 + 8) & 0x07ff == 0x07ff else {
                throw LisaError.invalid("Lisa 1 file \(id) has invalid leader labels")
            }
            let firstKey = UInt32(fileID) << 16
            guard let firstPages = tagIndex[firstKey], firstPages.count == 1,
                  let first = firstPages.first else {
                throw LisaError.invalid("Lisa 1 file \(id) has missing or ambiguous leader labels")
            }
            let next = Int(try tags.u16(first * 12 + 8) & 0x07ff)
            guard next != file.hint, next != 0x7ff,
                  try tags.u16(first * 12 + 10) & 0x07ff == 0x07ff else {
                throw LisaError.invalid("Lisa 1 file \(id) has an invalid leader link")
            }
            // Version 1 stores its large map on the second file-leader page.
            leader = Binary(bytes: try Binary(bytes: image.sectors).data(second * 512, 512))
        } else {
            leader = Binary(bytes: try page(file.hint))
        }
        let count = Int(try leader.u16(mapOffset + 6))
        let maximum = Int(try leader.u16(mapOffset + 4))
        guard count <= maximum, count <= (oldFileMap ? 84 : 10), mapOffset + 8 + count * 6 <= 512 else {
            throw LisaError.unsupported("Lisa file has an unsupported extent map")
        }
        var result = Data()
        var used = Set<Int>()
        var blocks: [Int] = []
        var extentEnds = Set<Int>()
        let declaredPages = Int(try leader.u32(mapOffset))
        for i in 0..<count {
            let start = Int(try leader.u32(mapOffset + 8 + i * 6))
            let length = Int(try leader.u16(mapOffset + 12 + i * 6))
            guard length > 0, start < image.sectors.count / 512 - base,
                  length <= image.sectors.count / 512 - base - start else {
                throw LisaError.invalid("invalid Lisa extent length or address")
            }
            extentEnds.insert(blocks.count + length - 1)
            for block in start..<(start + length) {
                guard used.insert(block).inserted else { throw LisaError.invalid("overlapping Lisa extents") }
                blocks.append(block)
            }
        }
        guard blocks.count == declaredPages, file.size <= blocks.count * 512 else {
            throw LisaError.invalid("Lisa file \(id) extents are incomplete (declared \(declaredPages), mapped \(blocks.count), size \(file.size))")
        }
        let tags = Binary(bytes: image.tags)
        let needed = (file.size + 511) / 512
        for (index, block) in blocks.prefix(needed).enumerated() {
            guard block >= 0, base + block < image.sectors.count / 512 else {
                throw LisaError.invalid("Lisa page address is out of bounds")
            }
            let expectedPrevious = index == 0 ? 0x7ff : blocks[index - 1]
            let expectedNext = index + 1 == blocks.count ? 0x7ff : blocks[index + 1]
            let physical: Int
            if oldFileMap {
                physical = try taggedBlock(id: UInt16(id), index: index, previous: expectedPrevious,
                                           next: expectedNext, allowEnd: extentEnds.contains(index))
            } else {
                physical = base + block
            }
            let bytes = try Binary(bytes: image.sectors).data(physical * 512, 512)
            let tag = physical * 12
            let previous = Int(try tags.u16(tag + 10) & 0x7ff)
            let next = Int(try tags.u16(tag + 8) & 0x7ff)
            guard try tags.u16(tag + 4) == id, try tags.u16(tag + 6) == index,
                  previous == expectedPrevious,
                  (next == expectedNext
                   || (extentEnds.contains(index) && next == 0x7ff)) else {
                throw LisaError.invalid("Lisa file \(id) page \(index) labels do not match its extent map")
            }
            result.append(bytes)
        }
        return Data(result.prefix(file.size))
    }

    func flatCatalog() throws -> [LisaRecord] {
        let catalog = Binary(bytes: try file(4))
        guard catalog.bytes.count % 54 == 0 else { throw LisaError.invalid("invalid Lisa 2 catalog length") }
        var records: [LisaRecord] = []
        for offset in stride(from: 0, to: catalog.bytes.count, by: 54) {
            let kind = Int(try catalog.u8(offset + 34))
            if kind == 0 || (6...8).contains(kind) { continue }
            guard (2...5).contains(kind) else { throw LisaError.unsupported("unknown Lisa 2 catalog entry type \(kind)") }
            let length = Int(try catalog.u8(offset))
            guard length > 0, length <= 32 else { throw LisaError.invalid("invalid Lisa catalog name") }
            let nameData = try catalog.data(offset + 1, length)
            guard !nameData.contains(0), let name = String(data: nameData, encoding: .macOSRoman) else {
                throw LisaError.invalid("invalid Lisa catalog name")
            }
            records.append(try LisaRecord(parent: 0, object: Int(catalog.u16(offset + 36)), kind: kind, name: name))
        }
        return records
    }

    func treeCatalog(root: Int, depth: Int) throws -> [LisaRecord] {
        var visited = Set<Int>()
        var catalogPages = Set<Int>()
        var records: [LisaRecord] = []
        func readNode(_ address: Int, level: Int) throws -> Int {
            guard visited.insert(address).inserted, visited.count <= image.sectors.count / 512 else {
                throw LisaError.invalid("cyclic Lisa catalog tree")
            }
            var data = Data()
            var block = address
            var previous = 0x7ff
            for i in 0..<4 {
                guard catalogPages.insert(block).inserted else { throw LisaError.invalid("cyclic or overlapping Lisa catalog pages") }
                let bytes = try page(block)
                let tag = Binary(bytes: image.tags)
                let offset = (base + block) * 12
                guard try tag.u16(offset + 4) == 4, try tag.u16(offset + 6) == i,
                      try Int(tag.u16(offset + 10) & 0x7ff) == previous else {
                    throw LisaError.invalid("Lisa catalog page labels do not match")
                }
                data.append(bytes)
                if i < 3 {
                    guard let next = try nextPage(block) else { throw LisaError.invalid("incomplete Lisa catalog page") }
                    previous = block
                    block = next
                }
            }
            let r = Binary(bytes: data)
            let count = Int(try r.u16(2036))
            let kind = try r.u8(2046)
            guard count <= 512, (kind == 0 && level == 1) || (kind == 1 && level > 1 && count > 0) else {
                throw LisaError.invalid("invalid Lisa catalog node")
            }
            for i in 0..<count {
                let offset = Int(try r.u16(2034 - i * 2)) + (kind == 1 ? 4 : 0)
                guard offset + 40 <= 2036 - count * 2 else { throw LisaError.invalid("invalid Lisa catalog entry") }
                let entryKind = Int(try r.u8(offset + 36))
                if entryKind == 0 || (6...8).contains(entryKind) { continue }
                guard (1...5).contains(entryKind) else {
                    throw LisaError.unsupported("unknown Lisa 3 catalog entry type \(entryKind)")
                }
                let bytes = try r.data(offset + 3, 33)
                guard let end = bytes.firstIndex(of: 0), end > 0,
                      let name = String(data: Data(bytes.prefix(end)), encoding: .macOSRoman) else {
                    throw LisaError.invalid("invalid Lisa catalog name")
                }
                records.append(try LisaRecord(parent: Int(r.u16(offset + 1)), object: Int(r.u16(offset + 38)),
                                              kind: entryKind, name: name))
            }
            if kind == 1 {
                var child = Int(try r.u32(0))
                for _ in 0..<count {
                    child = try readNode(child, level: level - 1)
                }
            }
            return Int(try r.u32(2042))
        }
        _ = try readNode(root, level: depth)
        return records
    }
}
