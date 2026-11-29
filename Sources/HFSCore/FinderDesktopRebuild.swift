import Foundation

private struct DesktopBundle {
    struct Mapping {
        let type: UInt32
        let local: UInt16
        let actual: Int16
        let offset: Int
    }

    let creator: UInt32
    let bytes: Data
    let mappings: [Mapping]

    init(_ bytes: Data) throws {
        let reader = Binary(bytes: bytes)
        _ = try reader.range(0, 8)
        creator = try reader.u32(0)
        self.bytes = bytes
        let rawCount = try reader.u16(6)
        let groups = rawCount == 0xffff ? 0 : Int(rawCount) + 1
        var mappings: [Mapping] = []
        var types = Set<UInt32>()
        var cursor = 8
        for _ in 0..<groups {
            _ = try reader.range(cursor, 6)
            let type = try reader.u32(cursor)
            guard [UInt32(0x49434e23), 0x46524546].contains(type), types.insert(type).inserted else {
                throw HFSError.unsupported("unsupported or duplicate Finder bundle mapping type")
            }
            let rawPairs = try reader.u16(cursor + 4)
            let count = rawPairs == 0xffff ? 0 : Int(rawPairs) + 1
            cursor += 6
            _ = try reader.range(cursor, count * 4)
            var locals = Set<UInt16>()
            for _ in 0..<count {
                let local = try reader.u16(cursor)
                guard locals.insert(local).inserted else { throw HFSError.invalid("duplicate bundle mapping") }
                mappings.append(try Mapping(type: type, local: local,
                                            actual: Int16(bitPattern: reader.u16(cursor + 2)), offset: cursor + 2))
                cursor += 4
            }
        }
        guard cursor == bytes.count else { throw HFSError.unsupported("unsupported trailing bundle data") }
        self.mappings = mappings
    }
}

private let desktopBundleType: UInt32 = 0x424e444c
private let desktopIconType: UInt32 = 0x49434e23
private let desktopReferenceType: UInt32 = 0x46524546
private let desktopIconTypes: [UInt32] = [0x49434e23, 0x69636c34, 0x69636c38, 0x69637323, 0x69637334, 0x69637338]

private func isCompressedResource(_ fork: ClassicResourceFork, type: UInt32, id: Int16) throws -> Bool {
    guard let attributes = fork.attributes(type: type, id: id),
          let data = fork.resource(type: type, id: id) else {
        throw HFSError.invalid("missing Finder resource")
    }
    // Some classic applications set this attribute on uncompressed resources.
    return attributes & 1 != 0 && data.starts(with: [0xa8, 0x9f, 0x65, 0x72])
}

private struct DesktopSource {
    let item: HFSEntry
    let fork: ClassicResourceFork
    let forkData: Data
    let bundle: DesktopBundle?
    var creator: UInt32 { bundle?.creator ?? item.creatorCode }
}

private struct DesktopApplication: Hashable {
    let creator: UInt32
    let parent: UInt32
    let name: String
}

private func desktopApplications(in volume: HFSVolume) -> [DesktopApplication: Int] {
    var counts: [DesktopApplication: Int] = [:]
    for item in volume.entries where !item.isDirectory && item.fileTypeCode == 0x4150504c {
        let application = DesktopApplication(creator: item.creatorCode,
                                             parent: volume.fileSystem == .mfs ? 0 : item.parentID,
                                             name: item.name)
        counts[application, default: 0] += 1
    }
    return counts
}

private func desktopSources(in volume: HFSVolume, excluding desktop: HFSEntry) throws -> [DesktopSource] {
    var sources: [DesktopSource] = []
    for item in volume.entries where !item.isDirectory && item.id != desktop.id {
        guard try Binary(bytes: item.finderInfo).u16(8) & 0x2000 != 0 else { continue }
        guard item.resourceSize > 0 else {
            throw HFSError.invalid("bundle flag is set but \(item.name) has no resource fork")
        }
        let forkData = try volume.data(for: item, fork: .resource)
        let fork = try ClassicResourceFork(data: forkData)
        let bundleIDs = fork.ids(type: desktopBundleType)
        let hasCompressedBundle = try bundleIDs.contains {
            try isCompressedResource(fork, type: desktopBundleType, id: $0)
        }
        if hasCompressedBundle {
            sources.append(DesktopSource(item: item, fork: fork, forkData: forkData, bundle: nil))
            continue
        }
        let matchingIDs = try bundleIDs.filter { id in
            guard let bytes = fork.resource(type: desktopBundleType, id: id) else {
                throw HFSError.invalid("missing application bundle")
            }
            return try Binary(bytes: bytes).u32(0) == item.creatorCode
        }
        guard !matchingIDs.isEmpty else {
            throw HFSError.unsupported("no Finder bundle in \(item.name) matches its creator")
        }
        for id in matchingIDs {
            guard let data = fork.resource(type: desktopBundleType, id: id) else {
                throw HFSError.invalid("missing application bundle")
            }
            sources.append(DesktopSource(item: item, fork: fork, forkData: forkData, bundle: try DesktopBundle(data)))
        }
    }
    return sources
}

public extension HFSVolume {
    /// Rebuilds supported Finder desktop associations in a copy of the image.
    func rebuildingFinderDesktop(modifiedAt: Date = Date()) throws -> Data {
        try rebuildFinderDesktop(modifiedAt: modifiedAt, previous: nil)
    }

    /// Synchronizes an existing desktop after a staged edit, without creating one if absent.
    func synchronizingFinderDesktop(after previous: HFSVolume, modifiedAt: Date = Date()) throws -> Data {
        guard fileSystem == previous.fileSystem else { throw HFSError.invalid("filesystem changed during edit") }
        let hadDesktop = previous.entries.contains(where: { $0.parentID == 2 && $0.isFinderDesktop })
        let hasDesktop = entries.contains(where: { $0.parentID == 2 && $0.isFinderDesktop })
        if !hasDesktop && !hadDesktop {
            return try container.replacingSectors(with: sectorData)
        }
        guard hasDesktop else {
            throw HFSError.invalid("Finder's Desktop disappeared during edit")
        }
        return try rebuildFinderDesktop(modifiedAt: modifiedAt, previous: hadDesktop ? previous : nil)
    }
}

private extension HFSVolume {
    func rebuildFinderDesktop(modifiedAt: Date, previous: HFSVolume?) throws -> Data {
        let reader = Binary(bytes: sectorData)
        guard (fileSystem == .hfs ? supportsForkReplacement && cleanlyUnmounted : supportsMFSForkReplacement),
              try reader.u16(1034) & 0x8080 == 0 else {
            throw HFSError.unsupported("desktop rebuilding requires an unlocked, untagged image and clean HFS volume")
        }
        var current = self
        var desktop = entries.first { $0.parentID == 2 && $0.isFinderDesktop }
        if desktop == nil {
            if fileSystem == .mfs {
                for item in entries where !item.isDirectory {
                    guard try Binary(bytes: item.finderInfo).u16(14) == 0 else {
                        throw HFSError.unsupported("missing MFS Desktop has unresolved Finder folder references")
                    }
                }
            }
            let empty = try ClassicResourceFork.empty()
            var resources = try empty.addingResource(type: 0x53545220, id: 0, name: nil,
                                                      payload: Data([10]) + Data("Finder 1.0".utf8), attributes: 0x04)
            if fileSystem == .mfs {
                let name = try HFSName(volumeName)
                var disk = MFSFinderFolders.record(kind: 4, parent: 0xfffe, vertical: 28, horizontal: 456,
                                                   rect: [62, 14, 250, 418], name: name.bytes,
                                                   timestamp: try insertionTimestamp(modifiedAt))
                let count = try entries.filter {
                    guard $0.parentID == 2 else { return false }
                    if $0.isDirectory { return true }
                    return try Binary(bytes: $0.finderInfo).u16(8) & 0x4000 == 0
                }.count
                guard count <= Int(UInt16.max) else { throw HFSError.unsupported("Finder folder has too many items") }
                disk.put16(UInt16(count), at: 60)
                resources = try ClassicResourceFork(data: resources).addingResource(
                    type: 0x464f424a, id: 0, name: name.bytes, payload: disk)
            }
            var info = Data(repeating: 0, count: 32)
            info.replaceSubrange(0..<8, with: Data("FNDRERIK".utf8))
            info.put16(0x4000, at: 8)
            let added = try current.addingFiles([
                HFSFileToImport(name: fileSystem == .mfs ? "DeskTop" : "Desktop",
                                dataFork: Data(), resourceFork: resources, finderInfo: info,
                                createdAt: modifiedAt, modifiedAt: modifiedAt)
            ], modifiedAt: modifiedAt)
            current = try HFSVolume(data: added)
            desktop = current.entries.first { $0.parentID == 2 && $0.isFinderDesktop }
        }
        guard let desktop, !desktop.isLocked else {
            throw HFSError.unsupported("Finder's Desktop file is missing or locked")
        }
        let oldSources: [DesktopSource]
        if let previous, let oldDesktop = previous.entries.first(where: { $0.parentID == 2 && $0.isFinderDesktop }) {
            oldSources = try desktopSources(in: previous, excluding: oldDesktop)
        } else {
            oldSources = []
        }
        var oldByCreator: [UInt32: DesktopSource] = [:]
        for source in oldSources {
            guard oldByCreator.updateValue(source, forKey: source.creator) == nil else {
                throw HFSError.unsupported("multiple files provide the same Finder bundle creator")
            }
        }
        let original = try current.data(for: desktop, fork: .resource)
        var resources = original
        var desktopFork = try ClassicResourceFork(data: resources)
        var installed: [UInt32: (id: Int16, bundle: DesktopBundle)] = [:]
        for id in desktopFork.ids(type: desktopBundleType) {
            guard let bytes = desktopFork.resource(type: desktopBundleType, id: id) else {
                throw HFSError.invalid("missing Finder bundle")
            }
            let bundle = try DesktopBundle(bytes)
            guard installed[bundle.creator] == nil else {
                throw HFSError.unsupported("multiple Finder bundles have the same creator")
            }
            installed[bundle.creator] = (id, bundle)
        }
        var sourceCreators = Set<UInt32>()
        let allTypes = [desktopBundleType, desktopReferenceType] + desktopIconTypes
        var used = Set(allTypes.flatMap { desktopFork.ids(type: $0) })
        func nextID() throws -> Int16 {
            guard let id = (128...32767).lazy.map(Int16.init).first(where: { !used.contains($0) }) else {
                throw HFSError.unsupported("Finder desktop resource IDs are exhausted")
            }
            used.insert(id)
            return id
        }
        let currentSources = try desktopSources(in: current, excluding: desktop)
        if previous == nil, let compressed = currentSources.first(where: { $0.bundle == nil }) {
            throw HFSError.unsupported("compressed Finder bundle in \(compressed.item.name) cannot be rebuilt")
        }
        for source in currentSources {
            let item = source.item
            let fork = source.fork
            let creator = source.creator
            if source.bundle == nil {
                guard creator != 0 else {
                    throw HFSError.unsupported("bundle in \(item.name) has an invalid creator")
                }
                guard let old = oldByCreator[creator], old.bundle == nil, old.forkData == source.forkData else {
                    throw HFSError.unsupported("compressed Finder bundle in \(item.name) cannot be rebuilt")
                }
                guard currentSources.filter({ $0.creator == creator }).count == 1 else {
                    throw HFSError.unsupported("multiple files provide the same Finder bundle creator")
                }
                guard sourceCreators.insert(creator).inserted else {
                    throw HFSError.unsupported("multiple files provide the same Finder bundle creator")
                }
                continue
            }
            guard let bundle = source.bundle else {
                throw HFSError.invalid("missing application bundle")
            }
            guard bundle.creator != 0 else {
                throw HFSError.unsupported("bundle in \(item.name) has an invalid creator")
            }
            if bundle.creator != 0x4d414353, !sourceCreators.insert(bundle.creator).inserted {
                throw HFSError.unsupported("multiple files provide the same Finder bundle creator")
            }
            if let old = oldByCreator[bundle.creator] {
                guard let oldBundle = old.bundle else {
                    throw HFSError.unsupported("compressed Finder bundle in \(old.item.name) cannot be synchronized")
                }
                if old.forkData == source.forkData { continue }
                if try desktopBundleMatches(bundle, in: fork, oldBundle, in: old.fork) {
                    continue
                }
            }
            if bundle.creator == 0x4d414353 {
                guard installed[bundle.creator] != nil else {
                    throw HFSError.unsupported("built-in Finder bundles require an existing Desktop")
                }
                continue
            }
            let existing = installed[bundle.creator]
            if let existing {
                guard let signature = desktopFork.resource(type: bundle.creator, id: 0),
                      signature.count == 6,
                      signature.prefix(4) == Data([0x77, 0x23, 0x11, 0x99]),
                      try Binary(bytes: signature).u16(4) == UInt16(bitPattern: existing.id) else {
                    throw HFSError.unsupported("unsupported Finder creator signature")
                }
                if try desktopBundleMatches(bundle, in: fork, existing.bundle, in: desktopFork) { continue }
            } else {
                guard desktopFork.ids(type: bundle.creator).isEmpty,
                      !allTypes.contains(bundle.creator),
                      ![UInt32(0x464f424a), 0x46434d54, 0x4150504c, 0x53545220].contains(bundle.creator) else {
                    throw HFSError.unsupported("Finder creator conflicts with an existing resource type")
                }
            }
            var mapped = bundle.bytes
            for mapping in bundle.mappings {
                let newID = try nextID()
                let types = mapping.type == desktopIconType ? desktopIconTypes : [mapping.type]
                var found = false
                for type in types {
                    guard let payload = fork.resource(type: type, id: mapping.actual) else { continue }
                    guard try !isCompressedResource(fork, type: type, id: mapping.actual) else {
                        throw HFSError.unsupported("compressed Finder resource in \(item.name) cannot be rebuilt")
                    }
                    if type == mapping.type { found = true }
                    resources = try desktopFork.addingResource(type: type, id: newID, name: nil,
                                                                payload: payload, attributes: 0x24)
                    desktopFork = try ClassicResourceFork(data: resources)
                }
                guard found else { throw HFSError.invalid("bundle references a missing resource") }
                mapped.put16(UInt16(bitPattern: newID), at: mapping.offset)
            }
            let bundleID = try existing?.id ?? nextID()
            resources = try desktopFork.addingResource(type: desktopBundleType, id: bundleID,
                name: existing == nil ? nil : desktopFork.name(type: desktopBundleType, id: bundleID),
                payload: mapped, attributes: 0x24, replacing: existing != nil)
            desktopFork = try ClassicResourceFork(data: resources)
            if existing == nil {
                var signature = Data([0x77, 0x23, 0x11, 0x99, 0, 0])
                signature.put16(UInt16(bitPattern: bundleID), at: 4)
                resources = try desktopFork.addingResource(type: bundle.creator, id: 0, name: nil,
                                                            payload: signature, attributes: 0x24)
                desktopFork = try ClassicResourceFork(data: resources)
            }
        }
        if previous != nil {
            for source in oldSources where !sourceCreators.contains(source.creator) {
                guard let bundle = source.bundle else {
                    throw HFSError.unsupported("compressed Finder bundle in \(source.item.name) cannot be synchronized")
                }
                if source.creator == 0x4d414353 { continue }
                guard let old = installed[source.creator] else { continue }
                guard let signature = desktopFork.resource(type: source.creator, id: 0),
                      signature.count == 6, signature.prefix(4) == Data([0x77, 0x23, 0x11, 0x99]),
                      try Binary(bytes: signature).u16(4) == UInt16(bitPattern: old.id),
                      try desktopBundleMatches(bundle, in: source.fork, old.bundle,
                                               in: desktopFork, allowMissingOptional: true) else {
                    throw HFSError.unsupported("cannot safely remove stale Finder associations for \(source.item.name)")
                }
                resources = try desktopFork.removingResource(type: desktopBundleType, id: old.id)
                desktopFork = try ClassicResourceFork(data: resources)
                resources = try desktopFork.removingResource(type: source.creator, id: 0)
                desktopFork = try ClassicResourceFork(data: resources)
            }
        }
        if previous.map({ desktopApplications(in: current) != desktopApplications(in: $0) }) ?? true {
            resources = try current.rebuildingApplicationLocations(in: desktopFork) ?? resources
        }
        if resources == original { return try current.container.replacingSectors(with: current.sectorData) }
        if fileSystem == .mfs {
            return try current.replacingMFSFork(id: desktop.id, fork: .resource, with: resources,
                                                modifiedAt: modifiedAt, allowDesktop: true)
        }
        return try current.resizingHFSResourceFork(id: desktop.id, with: resources, modifiedAt: modifiedAt)
    }
}

private func desktopBundleMatches(_ source: DesktopBundle, in sourceFork: ClassicResourceFork,
                                  _ destination: DesktopBundle, in desktopFork: ClassicResourceFork,
                                  allowMissingOptional: Bool = false) throws -> Bool {
    guard source.creator == destination.creator, source.bytes[4..<6] == destination.bytes[4..<6],
          source.mappings.count == destination.mappings.count else { return false }
    // Finder may shift local IDs by one and adjusts the icon ID inside each FREF.
    for shift in [0, 1] {
        var matches = true
        for mapping in source.mappings {
            let local = Int(mapping.local) + shift
            guard local <= Int(UInt16.max),
                  let target = destination.mappings.first(where: { $0.type == mapping.type && Int($0.local) == local }) else {
                matches = false
                break
            }
            let types = mapping.type == desktopIconType ? desktopIconTypes : [mapping.type]
            for type in types {
                var original = sourceFork.resource(type: type, id: mapping.actual)
                if type == mapping.type && original == nil {
                    throw HFSError.invalid("bundle references a missing resource")
                }
                if type == desktopReferenceType, shift != 0, var reference = original {
                    let iconID = Int(try Binary(bytes: reference).u16(4)) + shift
                    guard iconID <= Int(UInt16.max) else { throw HFSError.invalid("invalid FREF icon ID") }
                    reference.put16(UInt16(iconID), at: 4)
                    original = reference
                }
                let stored = desktopFork.resource(type: type, id: target.actual)
                if allowMissingOptional, type != mapping.type, stored == nil { continue }
                if original != stored {
                    matches = false
                    break
                }
            }
            if !matches { break }
        }
        if matches { return true }
    }
    return false
}
