import Foundation

public enum LisaDesktopToolIcon: Equatable, Sendable {
    case write, graph, calc, draw, list, project, terminal
}

public enum LisaDesktopIcon: Equatable, Sendable {
    case document(tool: LisaDesktopToolIcon?, stationery: Bool)
    case folder, clipboard, wastebasket, printer, calculator, computer
    case tray, clock, letter, tool, disk, slot, object
}

/// A read-only view of the Office System Desktop, backed by Lisa filesystem files.
public struct LisaDesktopVolume: ReadOnlyDiskVolume {
    public let name: String
    public let formatDescription: String
    public let entries: [ReadOnlyEntry]
    public let warnings: [String]
    public let icons: [Int: LisaDesktopIcon]
    public let diskEntryID: Int?
    public let singleObjectIDs: Set<Int>
    public let standardToolIcons: [Int: LisaDesktopToolIcon]
    private let volume: any ReadOnlyDiskVolume
    private let backingFiles: [Int: ReadOnlyEntry]
    private let applicationIconFiles: [Int: ReadOnlyEntry]

    public init?(volume: any ReadOnlyDiskVolume) throws {
        let catalogs = volume.entries.filter {
            !$0.isDirectory && $0.name.caseInsensitiveCompare("{!CATALOG}") == .orderedSame
        }
        guard !catalogs.isEmpty else { return nil }
        guard catalogs.count == 1, let catalog = catalogs.first else {
            throw LisaError.invalid("multiple Office Desktop catalogs")
        }
        let objects = try LisaDesktopCatalog.read(volume.data(for: catalog))
        var objectIDs: [Int: Int] = [:]
        for (index, object) in objects.enumerated() {
            guard object.id > 0, objectIDs.updateValue(index + 1, forKey: object.id) == nil else {
                throw LisaError.invalid("duplicate or invalid Office Desktop object ID")
            }
        }
        var childCounts: [Int: Int] = [:]
        for object in objects where object.parent != 0 {
            guard objectIDs[object.parent] != nil else {
                throw LisaError.invalid("Office Desktop object has a missing container")
            }
            childCounts[object.parent, default: 0] += 1
        }
        for object in objects {
            var ancestor = object.id
            var seen = Set<Int>()
            while ancestor != 0 {
                guard seen.insert(ancestor).inserted, let index = objectIDs[ancestor] else {
                    throw LisaError.invalid("cyclic Office Desktop hierarchy")
                }
                ancestor = objects[index - 1].parent
            }
        }
        let rawFiles = volume.entries.filter { !$0.isDirectory && $0.parentID == catalog.parentID }
        var toolNames: [Int: Set<String>] = [:]
        for object in objects where object.kind == 24 && object.tool > 0 {
            toolNames[object.tool, default: []].insert(object.name)
        }
        var entries: [ReadOnlyEntry] = []
        var icons: [Int: LisaDesktopIcon] = [:]
        var standardToolIcons: [Int: LisaDesktopToolIcon] = [:]
        var backing: [Int: ReadOnlyEntry] = [:]
        var applicationIconFiles: [Int: ReadOnlyEntry] = [:]
        var singleObjectIDs = Set<Int>()
        var nextID = objects.count + 1
        for (index, object) in objects.enumerated() {
            let id = index + 1
            icons[id] = object.icon(toolNames: toolNames)
            if let standardToolIcon = object.standardToolIcon(toolNames: toolNames) {
                standardToolIcons[id] = standardToolIcon
            }
            guard let parent = object.parent == 0 ? 0 : objectIDs[object.parent] else {
                throw LisaError.invalid("Office Desktop object has a missing container")
            }
            let files = object.filePrefix.map { prefix in
                rawFiles.filter { $0.name.uppercased().hasPrefix(prefix.uppercased()) }
            } ?? []
            if object.kind == 24 ||
                (!object.isContainer && childCounts[object.id, default: 0] == 0 && files.count > 1) {
                singleObjectIDs.insert(id)
            }
            if object.kind == 24, let prefix = object.filePrefix {
                let iconFiles = files.filter {
                    $0.name.caseInsensitiveCompare(prefix + "ICON") == .orderedSame
                }
                if iconFiles.count == 1, let iconFile = iconFiles.first {
                    applicationIconFiles[id] = iconFile
                }
            }
            let isFolder = object.isContainer || childCounts[object.id, default: 0] > 0 || files.count > 1
            entries.append(ReadOnlyEntry(id: id, parentID: parent, name: object.name,
                                         isDirectory: isFolder,
                                         size: files.count == 1 && !isFolder ? files[0].size : 0,
                                         isExtractable: isFolder || !files.isEmpty,
                                         typeDescription: object.typeDescription(toolNames: toolNames),
                                         fileID: nil))
            if isFolder {
                for file in files {
                    entries.append(ReadOnlyEntry(id: nextID, parentID: id, name: file.name,
                                                 isDirectory: false, size: file.size, fileID: nil))
                    backing[nextID] = file
                    nextID += 1
                }
            } else if let file = files.first {
                backing[id] = file
            }
        }
        self.name = volume.name
        self.formatDescription = volume.formatDescription
        self.entries = entries
        self.warnings = volume.warnings
        self.icons = icons
        self.diskEntryID = objectIDs[1]
        self.singleObjectIDs = singleObjectIDs
        self.standardToolIcons = standardToolIcons
        self.volume = volume
        self.backingFiles = backing
        self.applicationIconFiles = applicationIconFiles
    }

    public func data(for entry: ReadOnlyEntry) throws -> Data {
        guard let file = backingFiles[entry.id] else {
            throw LisaError.unsupported("Office Desktop object has no extractable backing file")
        }
        return try volume.data(for: file)
    }

    public func applicationIconData(for entryID: Int) throws -> Data? {
        guard let file = applicationIconFiles[entryID] else { return nil }
        return try volume.data(for: file)
    }
}

struct LisaDesktopObject {
    let parent: Int
    let id: Int
    let kind: Int
    let tool: Int
    let name: String

    private static let standardTools: [Int: (name: String, icon: LisaDesktopToolIcon)] = [
        1: ("LisaWrite", .write), 2: ("LisaGraph", .graph), 3: ("LisaCalc", .calc),
        4: ("LisaDraw", .draw), 5: ("LisaList", .list), 8: ("LisaProject", .project),
        10: ("LisaTerminal", .terminal)
    ]

    func icon(toolNames: [Int: Set<String>]) -> LisaDesktopIcon {
        switch kind {
        case 4, 5:
            let recorded = toolNames[tool, default: []]
            var knownTool: LisaDesktopToolIcon?
            if let standard = Self.standardTools[tool],
               recorded.isEmpty ||
                (recorded.count == 1 && recorded.first?.caseInsensitiveCompare(standard.name) == .orderedSame) {
                knownTool = standard.icon
            }
            return .document(tool: knownTool, stationery: kind == 5)
        case 2, 3, 16: return .folder
        case 6: return .wastebasket
        case 7: return .printer
        case 8: return .calculator
        case 9, 12...15: return .tray
        case 10, 11: return .computer
        case 17: return .clipboard
        case 19: return .clock
        case 20, 21: return .letter
        case 24: return .tool
        case 25...30, 36: return .disk
        case 31...34: return .slot
        default: return .object
        }
    }

    func standardToolIcon(toolNames: [Int: Set<String>]) -> LisaDesktopToolIcon? {
        guard kind == 24,
              let standard = Self.standardTools[tool],
              let recorded = toolNames[tool],
              recorded.count == 1,
              recorded.first?.caseInsensitiveCompare(standard.name) == .orderedSame else {
            return nil
        }
        return standard.icon
    }

    func typeDescription(toolNames: [Int: Set<String>]) -> String {
        switch kind {
        case 4, 5:
            let objectType = kind == 4 ? "document" : "stationery"
            guard tool > 0 else { return objectType.capitalized }
            let recorded = toolNames[tool, default: []]
            if recorded.count == 1, let toolName = recorded.first {
                return "\(toolName) \(objectType)"
            }
            if recorded.isEmpty {
                // Apple Office tool IDs observed on the original application disks.
                if let standard = Self.standardTools[tool] {
                    return "\(standard.name) \(objectType)"
                }
            }
            return "\(objectType.capitalized) (tool \(tool))"
        case 1: return "File"
        case 2: return "Desktop"
        case 3: return "Folder"
        case 6: return "Wastebasket"
        case 7: return "Printer"
        case 8: return "Calculator"
        case 9: return "Tray"
        case 10, 11: return "Computer"
        case 12, 13: return "In box"
        case 14, 15: return "Out box"
        case 16: return "Folder pad"
        case 17: return "Clipboard"
        case 19: return "Clock"
        case 20: return "Letter"
        case 21: return "Letter pad"
        case 24: return "Tool"
        case 25...30, 36: return "Disk"
        case 31...34: return "Slot"
        case 35: return "Macintosh document"
        default: return "Object (kind \(kind))"
        }
    }

    var isContainer: Bool {
        [2, 3, 6, 9, 12, 13, 14, 15, 16, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 36].contains(kind)
    }

    var filePrefix: String? {
        if [8, 10, 11, 19, 24].contains(kind) {
            return tool > 0 ? "{T\(tool)}" : nil
        }
        guard id > 100 else { return nil }
        return tool > 0 ? "{D\(id)T\(tool)}" : "{F\(id)}"
    }
}

enum LisaDesktopCatalog {
    static func read(_ data: Data) throws -> [LisaDesktopObject] {
        let binary = Binary(bytes: data)
        guard data.count >= 512, try binary.u16(0) == 0x9999,
              try binary.u16(0x42) == 0x9797, try binary.u8(2) <= 1 else {
            throw LisaError.invalid("unsupported Office Desktop catalog header")
        }
        let first = Int(try binary.u32(8))
        let recordCount = Int(try binary.u32(16))
        let pageSize = Int(try binary.u16(20))
        let depth = Int(try binary.u16(32))
        let root = Int(Int32(bitPattern: try binary.u32(34)))
        guard pageSize >= 512, pageSize % 512 == 0, first >= 512,
              depth <= 16, recordCount <= data.count / 56 else {
            throw LisaError.invalid("invalid Office Desktop catalog geometry")
        }
        if recordCount == 0 && root == -1 { return [] }
        guard depth > 0, root >= first else {
            throw LisaError.invalid("invalid Office Desktop root")
        }
        func page(_ offset: Int) throws -> (type: UInt16, next: Int, records: [Data]) {
            guard offset >= first, (offset - first) % pageSize == 0,
                  offset <= data.count, pageSize <= data.count - offset else {
                throw LisaError.invalid("Office Desktop page is out of bounds")
            }
            let descriptor = offset + pageSize - 12
            let count = Int(try binary.u16(descriptor))
            guard count <= (pageSize - 14) / 2 else {
                throw LisaError.invalid("invalid Office Desktop page record count")
            }
            let table = descriptor - (count + 1) * 2
            var offsets: [Int] = []
            for index in 0...count {
                offsets.append(Int(try binary.u16(descriptor - 2 - index * 2)))
            }
            guard offsets.allSatisfy({ $0 <= table - offset }),
                  zip(offsets, offsets.dropFirst()).allSatisfy({ $0 <= $1 }) else {
                throw LisaError.invalid("invalid Office Desktop record offsets")
            }
            var records: [Data] = []
            for index in 0..<count {
                records.append(try binary.data(offset + offsets[index], offsets[index + 1] - offsets[index]))
            }
            return (try binary.u16(descriptor + 2),
                    Int(Int32(bitPattern: try binary.u32(descriptor + 8))), records)
        }
        var offset = root
        var visited = Set<Int>()
        if depth > 1 {
            for _ in 1..<depth {
                guard visited.insert(offset).inserted else { throw LisaError.invalid("cyclic Office Desktop tree") }
                let node = try page(offset)
                guard node.type == 0x9797, let firstRecord = node.records.first, firstRecord.count >= 4 else {
                    throw LisaError.invalid("invalid Office Desktop branch")
                }
                offset = Int(Int32(bitPattern: try Binary(bytes: firstRecord).u32(0)))
            }
        }
        var objects: [LisaDesktopObject] = []
        while offset != -1 {
            guard visited.insert(offset).inserted else { throw LisaError.invalid("cyclic Office Desktop leaf chain") }
            let leaf = try page(offset)
            guard leaf.type == 0x9999 else { throw LisaError.invalid("invalid Office Desktop leaf") }
            for record in leaf.records {
                guard record.count >= 56 else { throw LisaError.invalid("short Office Desktop record") }
                let fields = Binary(bytes: record)
                let length = Int(Int16(bitPattern: try fields.u16(4)))
                let nameOffset = Int(Int16(bitPattern: try fields.u16(6)))
                guard length > 0, nameOffset >= 56, nameOffset <= record.count,
                      length <= record.count - nameOffset,
                      let name = String(data: try fields.data(nameOffset, length), encoding: .macOSRoman),
                      !name.contains("\0") else {
                    throw LisaError.invalid("invalid Office Desktop object name")
                }
                objects.append(LisaDesktopObject(
                    parent: Int(Int32(bitPattern: try fields.u32(0))),
                    id: Int(Int32(bitPattern: try fields.u32(8))),
                    kind: Int(Int16(bitPattern: try fields.u16(12))),
                    tool: Int(Int32(bitPattern: try fields.u32(42))), name: name))
                guard objects.count <= recordCount else {
                    throw LisaError.invalid("Office Desktop record count mismatch")
                }
            }
            offset = leaf.next
        }
        guard objects.count == recordCount else {
            throw LisaError.invalid("Office Desktop record count mismatch")
        }
        return objects
    }
}
