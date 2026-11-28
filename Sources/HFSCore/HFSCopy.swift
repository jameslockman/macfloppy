import Foundation

public struct HFSCopiedItem: Codable, Sendable {
    let name: String
    let isDirectory: Bool
    let isLocked: Bool
    let finderInfo: Data
    let createdAt: Date
    let modifiedAt: Date
    let data: Data
    let resource: Data
    let children: [HFSCopiedItem]
}

public extension HFSVolume {
    func copiedItems(ids: [UInt32]) throws -> [HFSCopiedItem] {
        guard !ids.isEmpty, Set(ids).count == ids.count, !ids.contains(2) else {
            throw HFSError.invalid("choose distinct non-root items to copy")
        }
        let selected = Set(ids)
        let roots = try ids.map { try entry(id: $0) }.filter { item in
            var ancestor = item.parentID
            while ancestor != 2 {
                if selected.contains(ancestor) { return false }
                ancestor = try entry(id: ancestor).parentID
            }
            return true
        }
        func snapshot(_ item: HFSEntry) throws -> HFSCopiedItem {
            HFSCopiedItem(name: item.name, isDirectory: item.isDirectory, isLocked: item.isLocked,
                          finderInfo: item.finderInfo, createdAt: item.createdAt, modifiedAt: item.modifiedAt,
                          data: item.isDirectory ? Data() : try data(for: item),
                          resource: item.isDirectory ? Data() : try data(for: item, fork: .resource),
                          children: try entries.filter { $0.parentID == item.id }.map(snapshot))
        }
        return try roots.map(snapshot)
    }

    func addingCopiedItems(_ items: [HFSCopiedItem], to directoryID: UInt32) throws -> Data {
        guard !items.isEmpty else { throw HFSError.invalid("no items to paste") }
        guard try entry(id: directoryID).isDirectory else { throw HFSError.unsupported("destination must be a folder") }
        if fileSystem == .mfs {
            var current = self
            var result: Data?
            func encoded(_ name: String) throws -> Data {
                guard let data = name.data(using: .macOSRoman) else {
                    throw HFSError.unsupported("invalid MFS filename: \(name)")
                }
                return data
            }
            func copy(_ item: HFSCopiedItem, parent: UInt32) throws {
                let existing = Set(try current.entries.filter {
                    $0.id != 2 && ($0.parentID == parent || (!item.isDirectory && !$0.isDirectory))
                }.map { HFSName.sortKey(try encoded($0.name)) })
                var name = item.name
                let original = try encoded(name)
                let maximum = item.isDirectory ? 31 : 63
                guard !original.isEmpty, original.count <= maximum else {
                    throw HFSError.unsupported("invalid MFS filename: \(name)")
                }
                if existing.contains(HFSName.sortKey(original)) {
                    var number = 1
                    repeat {
                        let suffix = number == 1 ? " copy" : " copy \(number)"
                        var prefix = item.name
                        while try !prefix.isEmpty && encoded(prefix + suffix).count > maximum {
                            prefix.removeLast()
                        }
                        guard !prefix.isEmpty else { throw HFSError.unsupported("cannot make a valid copy name") }
                        name = prefix + suffix
                        number += 1
                    } while existing.contains(HFSName.sortKey(try encoded(name)))
                }
                if item.isDirectory {
                    guard item.data.isEmpty, item.resource.isEmpty, !item.isLocked else {
                        throw HFSError.invalid("invalid copied folder")
                    }
                    let oldIDs = Set(current.entries.filter(\.isDirectory).map(\.id))
                    let image = try current.addingFolder(name: name, to: parent, finderInfo: item.finderInfo,
                                                         createdAt: item.createdAt, folderModifiedAt: item.modifiedAt)
                    current = try HFSVolume(data: image)
                    result = image
                    guard let folder = current.entries.first(where: { $0.isDirectory && !oldIDs.contains($0.id) }) else {
                        throw HFSError.invalid("copied folder missing")
                    }
                    for child in item.children { try copy(child, parent: folder.id) }
                } else {
                    guard item.children.isEmpty else { throw HFSError.invalid("invalid copied file") }
                    let file = HFSFileToImport(name: name, dataFork: item.data, resourceFork: item.resource,
                                               finderInfo: item.finderInfo, createdAt: item.createdAt,
                                               modifiedAt: item.modifiedAt, locked: item.isLocked)
                    let image = try current.addingFiles([file], to: parent)
                    current = try HFSVolume(data: image)
                    result = image
                }
            }
            for item in items { try copy(item, parent: directoryID) }
            guard let result else { throw HFSError.invalid("no items copied") }
            return result
        }
        var current = self
        var result: Data?
        let now = Date()
        func copy(_ item: HFSCopiedItem, parent: UInt32, name: String, parentDate: Date) throws {
            if item.isDirectory {
                guard item.data.isEmpty, item.resource.isEmpty, !item.isLocked else {
                    throw HFSError.invalid("invalid copied folder")
                }
                let oldIDs = Set(current.entries.map(\.id))
                let image = try current.addingFolder(name: name, to: parent, modifiedAt: now,
                                                     finderInfo: item.finderInfo, createdAt: item.createdAt,
                                                     folderModifiedAt: item.modifiedAt, parentModifiedAt: parentDate)
                current = try HFSVolume(data: image)
                result = image
                guard let folder = current.entries.first(where: { !oldIDs.contains($0.id) }) else {
                    throw HFSError.invalid("copied folder missing")
                }
                for child in item.children {
                    try copy(child, parent: folder.id, name: child.name, parentDate: item.modifiedAt)
                }
            } else {
                guard item.children.isEmpty else { throw HFSError.invalid("invalid copied file") }
                let file = HFSFileToImport(name: name, dataFork: item.data, resourceFork: item.resource,
                                           finderInfo: item.finderInfo, createdAt: item.createdAt,
                                           modifiedAt: item.modifiedAt, locked: item.isLocked)
                let image = try current.addingFiles([file], to: parent, modifiedAt: now, parentModifiedAt: parentDate)
                current = try HFSVolume(data: image)
                result = image
            }
        }
        for item in items {
            let existing = Set(try current.entries.filter { $0.parentID == directoryID }.map { try HFSName($0.name).sortKey })
            var name = item.name
            if existing.contains(try HFSName(name).sortKey) {
                var number = 1
                repeat {
                    let suffix = number == 1 ? " copy" : " copy \(number)"
                    var prefix = item.name
                    while !prefix.isEmpty && (try? HFSName(prefix + suffix)) == nil { prefix.removeLast() }
                    guard !prefix.isEmpty else { throw HFSError.unsupported("cannot make a valid copy name") }
                    name = prefix + suffix
                    number += 1
                } while existing.contains(try HFSName(name).sortKey)
            }
            try copy(item, parent: directoryID, name: name, parentDate: now)
        }
        guard let result else { throw HFSError.invalid("no items copied") }
        return result
    }
}
