import Foundation

public extension HFSEntry {
    var fileTypeCode: UInt32 { isDirectory ? 0 : Self.code(finderInfo, at: 0) }
    var creatorCode: UInt32 { isDirectory ? 0 : Self.code(finderInfo, at: 4) }
    var fileTypeName: String { isDirectory ? "Folder" : Self.label(fileTypeCode) }
    var creatorName: String { Self.label(creatorCode) }

    private static func code(_ data: Data, at offset: Int) -> UInt32 {
        data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func label(_ code: UInt32) -> String {
        guard code != 0 else { return "-" }
        let bytes = (0..<4).map { UInt8(truncatingIfNeeded: code >> (24 - $0 * 8)) }
        guard bytes.allSatisfy({ (32...126).contains($0) }) else {
            return String(format: "0x%08X", code)
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

public struct ClassicIconCatalog: Sendable {
    public let icons: [UInt32: Data]
    public let diagnostics: [UInt32: String]

    public init(volume: HFSVolume) {
        var forks: [UInt32: ClassicResourceFork] = [:]
        var notes: [UInt32: String] = [:]
        var remainingBytes = volume.sectorData.count
        for entry in volume.entries where !entry.isDirectory && entry.resourceSize > 0 {
            do {
                guard entry.resourceSize <= remainingBytes else {
                    throw HFSError.invalid("resource forks collectively exceed image capacity")
                }
                remainingBytes -= entry.resourceSize
                forks[entry.id] = try ClassicResourceFork(data: volume.data(for: entry, fork: .resource))
            } catch {
                notes[entry.id] = "Cannot inspect icon resources: \(error)"
            }
        }
        struct Association: Hashable { let creator: UInt32; let type: UInt32 }
        struct Candidate { let provider: UInt32; let data: Data }
        var associations: [Association: [Candidate]] = [:]
        for entry in volume.entries {
            guard let fork = forks[entry.id] else { continue }
            for id in fork.ids(type: iconCode("BNDL")) {
                do {
                    guard let data = fork.resource(type: iconCode("BNDL"), id: id) else { continue }
                    let bundle = try IconBundle(data: data)
                    for reference in (bundle.mappings[iconCode("FREF")] ?? [:]).sorted(by: { $0.key < $1.key }) {
                        guard let data = fork.resource(type: iconCode("FREF"), id: reference.value) else {
                            throw HFSError.invalid("BNDL references a missing FREF")
                        }
                        let reader = Binary(bytes: data)
                        _ = try reader.range(0, 7)
                        _ = try reader.range(7, Int(reader.u8(6)))
                        let type = try reader.u32(0)
                        let local = Int16(bitPattern: try reader.u16(4))
                        guard let actual = bundle.mappings[iconCode("ICN#")]?[local]
                                ?? bundle.mappings[iconCode("ics#")]?[local],
                              let family = try iconFamily(fork, baseID: actual, localID: local,
                                                          mappings: bundle.mappings) else { continue }
                        associations[Association(creator: bundle.creator, type: type), default: []]
                            .append(Candidate(provider: entry.id, data: family))
                    }
                } catch {
                    notes[entry.id] = "Cannot recover a bundled icon: \(error)"
                }
            }
        }
        var recovered: [UInt32: Data] = [:]
        for entry in volume.entries {
            do {
                let flags = try Binary(bytes: entry.finderInfo).u16(8)
                if flags & 0x0400 != 0 {
                    let provider: UInt32?
                    if entry.isDirectory {
                        provider = volume.entries.first {
                            $0.parentID == entry.id && !$0.isDirectory && $0.name == "Icon\r"
                        }?.id
                    } else {
                        provider = entry.id
                    }
                    if let provider, let fork = forks[provider],
                       let family = try iconFamily(fork, baseID: -16455) {
                        recovered[entry.id] = family
                        continue
                    }
                    notes[entry.id] = provider.flatMap { notes[$0] }
                        ?? "Custom icon flag is set, but no supported custom-icon resource was found."
                    continue
                }
                guard !entry.isDirectory else { continue }
                let candidates = associations[Association(creator: entry.creatorCode, type: entry.fileTypeCode)] ?? []
                let own = candidates.filter { $0.provider == entry.id }
                let eligible = own.isEmpty ? candidates : own
                let families = Set(eligible.map(\.data))
                if families.count == 1 {
                    recovered[entry.id] = families.first
                } else if families.count > 1 {
                    notes[entry.id] = "Multiple bundle icons match this creator/type; no arbitrary icon was chosen."
                }
            } catch {
                notes[entry.id] = "Cannot recover this icon: \(error)"
            }
        }
        icons = recovered
        diagnostics = notes
    }
}

private func iconCode(_ value: String) -> UInt32 {
    value.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
}

struct ClassicResourceFork {
    private struct Key: Hashable { let type: UInt32; let id: Int16 }
    private let data: Data
    private var ranges: [Key: Range<Int>] = [:]
    private var names: [Key: Data] = [:]
    private var attributes: [Key: UInt8] = [:]

    init(data: Data) throws {
        self.data = data
        let reader = Binary(bytes: data)
        _ = try reader.range(0, 16)
        let dataStart = Int(try reader.u32(0))
        let mapStart = Int(try reader.u32(4))
        let dataRange = try reader.range(dataStart, Int(reader.u32(8)))
        let mapRange = try reader.range(mapStart, Int(reader.u32(12)))
        guard dataStart >= 16, mapStart >= 16, mapRange.count >= 28,
              !dataRange.overlaps(mapRange) else {
            throw HFSError.invalid("invalid resource-fork data/map regions")
        }
        func inMap(_ offset: Int, _ count: Int) throws {
            guard offset >= mapRange.lowerBound, offset <= mapRange.upperBound,
                  count >= 0, count <= mapRange.upperBound - offset else {
                throw HFSError.invalid("resource map reference exceeds map bounds")
            }
        }
        let types = mapStart + Int(try reader.u16(mapStart + 24))
        let names = mapStart + Int(try reader.u16(mapStart + 26))
        guard types >= mapStart + 28, names >= mapStart + 28 else {
            throw HFSError.invalid("resource lists overlap the map header")
        }
        try inMap(types, 2)
        try inMap(names, 0)
        let count = Int(try reader.u16(types)) + 1
        let typeCount = count == 65_536 ? 0 : count
        try inMap(types + 2, typeCount * 8)
        var seenTypes = Set<UInt32>()
        var referencesEnd = types + 2 + typeCount * 8
        for index in 0..<typeCount {
            let record = types + 2 + index * 8
            let type = try reader.u32(record)
            guard seenTypes.insert(type).inserted else { throw HFSError.invalid("duplicate resource type") }
            let count = Int(try reader.u16(record + 4)) + 1
            let resourceCount = count == 65_536 ? 0 : count
            let references = types + Int(try reader.u16(record + 6))
            guard references >= referencesEnd else {
                throw HFSError.invalid("resource reference lists overlap or are out of order")
            }
            try inMap(references, resourceCount * 12)
            referencesEnd = references + resourceCount * 12
            guard referencesEnd <= names else {
                throw HFSError.invalid("resource references overlap the name list")
            }
            for index in 0..<resourceCount {
                let reference = references + index * 12
                let id = Int16(bitPattern: try reader.u16(reference))
                let nameOffset = try reader.u16(reference + 2)
                var nameData: Data?
                if nameOffset != 0xffff {
                    let name = names + Int(nameOffset)
                    try inMap(name, 1)
                    let length = Int(try reader.u8(name))
                    try inMap(name + 1, length)
                    nameData = try reader.data(name + 1, length)
                }
                let offset = Int(try reader.u32(reference + 4) & 0x00ff_ffff)
                let start = dataStart + offset
                guard start <= dataRange.upperBound, 4 <= dataRange.upperBound - start else {
                    throw HFSError.invalid("resource length exceeds data bounds")
                }
                let length = Int(try reader.u32(start))
                guard length <= dataRange.upperBound - start - 4 else {
                    throw HFSError.invalid("resource payload exceeds data bounds")
                }
                let key = Key(type: type, id: id)
                guard ranges[key] == nil else { throw HFSError.invalid("duplicate resource ID") }
                ranges[key] = (start + 4)..<(start + 4 + length)
                self.names[key] = nameData
                attributes[key] = try reader.u8(reference + 4)
            }
        }
    }

    func resource(type: UInt32, id: Int16) -> Data? {
        ranges[Key(type: type, id: id)].map { data.subdata(in: $0) }
    }

    func ids(type: UInt32) -> [Int16] {
        ranges.keys.filter { $0.type == type }.map(\.id).sorted()
    }

    func name(type: UInt32, id: Int16) -> Data? {
        names[Key(type: type, id: id)]
    }

    func attributes(type: UInt32, id: Int16) -> UInt8? {
        attributes[Key(type: type, id: id)]
    }

    func replacingResource(type: UInt32, id: Int16, payload: Data) throws -> Data {
        guard let range = ranges[Key(type: type, id: id)], range.count == payload.count else {
            throw HFSError.invalid("resource replacement must preserve its length")
        }
        var result = data
        result.replaceSubrange(range, with: payload)
        _ = try ClassicResourceFork(data: result)
        return result
    }

    func changingResourceID(type: UInt32, from oldID: Int16, to newID: Int16) throws -> Data {
        guard ranges[Key(type: type, id: oldID)] != nil,
              ranges[Key(type: type, id: newID)] == nil else {
            throw HFSError.invalid("resource is missing or destination ID is in use")
        }
        let reader = Binary(bytes: data)
        let map = Int(try reader.u32(4))
        let types = map + Int(try reader.u16(map + 24))
        let count = Int(try reader.u16(types)) + 1
        for index in 0..<count {
            let record = types + 2 + index * 8
            guard try reader.u32(record) == type else { continue }
            let referenceCount = Int(try reader.u16(record + 4)) + 1
            let references = types + Int(try reader.u16(record + 6))
            for index in 0..<referenceCount {
                let offset = references + index * 12
                if try reader.u16(offset) == UInt16(bitPattern: oldID) {
                    var result = data
                    result.put16(UInt16(bitPattern: newID), at: offset)
                    _ = try ClassicResourceFork(data: result)
                    return result
                }
            }
        }
        throw HFSError.invalid("missing resource reference")
    }

    func removingResource(type: UInt32, id: Int16) throws -> Data {
        guard ranges[Key(type: type, id: id)] != nil else {
            throw HFSError.invalid("missing resource reference")
        }
        let reader = Binary(bytes: data)
        let map = Int(try reader.u32(4))
        let types = map + Int(try reader.u16(map + 24))
        let typeCount = Int(try reader.u16(types)) + 1
        var groups: [[Data]] = []
        var removed = false
        for index in 0..<typeCount {
            let record = types + 2 + index * 8
            let groupType = try reader.u32(record)
            let rawCount = try reader.u16(record + 4)
            let count = rawCount == 0xffff ? 0 : Int(rawCount) + 1
            let references = types + Int(try reader.u16(record + 6))
            var group: [Data] = []
            for index in 0..<count {
                let ref = try reader.data(references + index * 12, 12)
                let refID = try Binary(bytes: ref).u16(0)
                if groupType == type && refID == UInt16(bitPattern: id) {
                    removed = true
                } else {
                    group.append(ref)
                }
            }
            groups.append(group)
        }
        guard removed else { throw HFSError.invalid("missing resource reference") }
        var result = data
        var cursor = types + 2 + typeCount * 8
        for (index, group) in groups.enumerated() {
            let record = types + 2 + index * 8
            result.put16(group.isEmpty ? 0xffff : UInt16(group.count - 1), at: record + 4)
            result.put16(UInt16(cursor - types), at: record + 6)
            for ref in group {
                result.replaceSubrange(cursor..<(cursor + 12), with: ref)
                cursor += 12
            }
        }
        _ = try ClassicResourceFork(data: result)
        return result
    }

    func addingResource(type: UInt32, id: Int16, name: Data?, payload: Data, attributes: UInt8 = 0,
                        replacing: Bool = false) throws -> Data {
        let exists = ranges[Key(type: type, id: id)] != nil
        guard exists == replacing, (name?.count ?? 0) <= 255 else {
            throw HFSError.invalid("resource already exists or is missing, or invalid resource name")
        }
        let r = Binary(bytes: data)
        let dataStart = Int(try r.u32(0))
        let dataLength = Int(try r.u32(8))
        let mapStart = Int(try r.u32(4))
        let mapLength = Int(try r.u32(12))
        let types = mapStart + Int(try r.u16(mapStart + 24))
        let namesStart = mapStart + Int(try r.u16(mapStart + 26))
        let typeCount = Int(try r.u16(types)) == 0xffff ? 0 : Int(try r.u16(types)) + 1
        var groups: [(type: UInt32, references: [Data])] = []
        for index in 0..<typeCount {
            let record = types + 2 + index * 8
            let count = Int(try r.u16(record + 4)) == 0xffff ? 0 : Int(try r.u16(record + 4)) + 1
            let start = types + Int(try r.u16(record + 6))
            var refs: [Data] = []
            for index in 0..<count { refs.append(try r.data(start + index * 12, 12)) }
            groups.append((try r.u32(record), refs))
        }
        var names = try r.data(namesStart, mapStart + mapLength - namesStart)
        let nameOffset: UInt16
        if let name {
            guard names.count < Int(UInt16.max) else { throw HFSError.unsupported("resource name list is full") }
            nameOffset = UInt16(names.count)
            names.append(UInt8(name.count))
            names.append(name)
        } else { nameOffset = 0xffff }
        guard dataLength <= 0x00ff_ffff, payload.count <= Int(UInt32.max),
              groups.count < Int(UInt16.max) else { throw HFSError.unsupported("resource fork is full") }
        var reference = Data(repeating: 0, count: 12)
        reference.put16(UInt16(bitPattern: id), at: 0)
        reference.put16(nameOffset, at: 2)
        reference.put32(UInt32(dataLength), at: 4)
        reference[4] = attributes
        if replacing {
            guard let index = groups.firstIndex(where: { $0.type == type }),
                  let ref = groups[index].references.firstIndex(where: {
                      (try? Binary(bytes: $0).u16(0)) == UInt16(bitPattern: id)
                  }) else { throw HFSError.invalid("missing resource reference") }
            reference[4] = groups[index].references[ref][4]
            groups[index].references[ref] = reference
        } else if let index = groups.firstIndex(where: { $0.type == type }) {
            guard groups[index].references.count < Int(UInt16.max) else {
                throw HFSError.unsupported("resource type is full")
            }
            groups[index].references.append(reference)
        } else { groups.append((type, [reference])) }
        let refsStart = 2 + groups.count * 8
        let refsLength = groups.reduce(0) { $0 + $1.references.count * 12 }
        let namesOffset = 28 + refsStart + refsLength
        guard namesOffset <= Int(UInt16.max), 28 + refsStart <= Int(UInt16.max),
              names.count <= Int(UInt16.max) - namesOffset else {
            throw HFSError.unsupported("resource map is full")
        }
        var map = try r.data(mapStart, 28)
        map.put16(28, at: 24)
        map.put16(UInt16(namesOffset), at: 26)
        var typeList = Data(repeating: 0, count: refsStart + refsLength)
        typeList.put16(UInt16(groups.count - 1), at: 0)
        var cursor = refsStart
        for (index, group) in groups.enumerated() {
            let offset = 2 + index * 8
            typeList.put32(group.type, at: offset)
            typeList.put16(group.references.isEmpty ? 0xffff : UInt16(group.references.count - 1), at: offset + 4)
            typeList.put16(UInt16(cursor), at: offset + 6)
            for ref in group.references {
                typeList.replaceSubrange(cursor..<(cursor + 12), with: ref)
                cursor += 12
            }
        }
        map.append(typeList)
        map.append(names)
        var output = try r.data(0, dataStart)
        output.append(try r.data(dataStart, dataLength))
        var length = Data(repeating: 0, count: 4)
        length.put32(UInt32(payload.count), at: 0)
        output.append(length)
        output.append(payload)
        let newMapStart = output.count
        guard newMapStart <= Int(UInt32.max), map.count <= Int(UInt32.max),
              dataLength + 4 + payload.count <= Int(UInt32.max) else {
            throw HFSError.unsupported("resource fork is too large")
        }
        output.put32(UInt32(newMapStart), at: 4)
        output.put32(UInt32(dataLength + 4 + payload.count), at: 8)
        output.put32(UInt32(map.count), at: 12)
        map.replaceSubrange(0..<16, with: output.prefix(16))
        output.append(map)
        _ = try ClassicResourceFork(data: output)
        return output
    }

    static func empty() throws -> ClassicResourceFork {
        var data = Data(repeating: 0, count: 286)
        data.put32(256, at: 0)
        data.put32(256, at: 4)
        data.put32(30, at: 12)
        data.replaceSubrange(256..<272, with: data.prefix(16))
        data.put16(28, at: 280)
        data.put16(30, at: 282)
        data.put16(0xffff, at: 284)
        return try ClassicResourceFork(data: data)
    }
}

private struct IconBundle {
    let creator: UInt32
    var mappings: [UInt32: [Int16: Int16]] = [:]

    init(data: Data) throws {
        let reader = Binary(bytes: data)
        _ = try reader.range(0, 8)
        creator = try reader.u32(0)
        let count = Int(try reader.u16(6)) + 1
        var cursor = 8
        for _ in 0..<(count == 65_536 ? 0 : count) {
            _ = try reader.range(cursor, 6)
            let type = try reader.u32(cursor)
            guard mappings[type] == nil else { throw HFSError.invalid("duplicate BNDL mapping type") }
            let count = Int(try reader.u16(cursor + 4)) + 1
            let pairs = count == 65_536 ? 0 : count
            cursor += 6
            _ = try reader.range(cursor, pairs * 4)
            var ids: [Int16: Int16] = [:]
            for _ in 0..<pairs {
                let local = Int16(bitPattern: try reader.u16(cursor))
                let actual = Int16(bitPattern: try reader.u16(cursor + 2))
                guard ids[local] == nil else { throw HFSError.invalid("duplicate BNDL local icon ID") }
                ids[local] = actual
                cursor += 4
            }
            mappings[type] = ids
        }
    }
}

private func iconFamily(_ fork: ClassicResourceFork, baseID: Int16, localID: Int16? = nil,
                        mappings: [UInt32: [Int16: Int16]] = [:]) throws -> Data? {
    var family = Data("icns".utf8) + Data(repeating: 0, count: 4)
    let groups = [
        [("ICN#", 256), ("icl4", 512), ("icl8", 1024)],
        [("ics#", 64), ("ics4", 128), ("ics8", 256)]
    ]
    for group in groups {
        let maskType = iconCode(group[0].0)
        let maskID = localID.flatMap { mappings[maskType]?[$0] } ?? baseID
        guard fork.resource(type: maskType, id: maskID) != nil else { continue }
        for (name, size) in group {
            let type = iconCode(name)
            let id = localID.flatMap { mappings[type]?[$0] } ?? maskID
            guard let payload = fork.resource(type: type, id: id) else { continue }
            guard payload.count == size else { throw HFSError.invalid("invalid \(name) icon dimensions") }
            var chunk = Data(name.utf8) + Data(repeating: 0, count: 4)
            chunk.put32(UInt32(payload.count + 8), at: 4)
            family.append(chunk)
            family.append(payload)
        }
    }
    guard family.count > 8 else { return nil }
    family.put32(UInt32(family.count), at: 4)
    return family
}
