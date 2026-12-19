import Foundation

public struct LisaDocumentSnapshot: Codable, Sendable {
    let version: Int
    let record: Data
    let files: [LisaFilesystemEditing.FileSnapshot]
    let filesystemVersion: Int?
}

extension LisaVolume {
    public static func addingDesktopDocuments(_ snapshots: [LisaDocumentSnapshot], to data: Data,
                                              parentEntryID: Int) throws -> Data {
        guard !snapshots.isEmpty else { throw LisaError.invalid("no Office documents to copy") }
        func objects(_ image: Data) throws -> [LisaDesktopObject] {
            let volume = try LisaVolume(data: image)
            let catalogs = volume.entries.filter {
                !$0.isDirectory && $0.name.caseInsensitiveCompare("{!CATALOG}") == .orderedSame
            }
            guard catalogs.count == 1, let catalog = catalogs.first else {
                throw LisaError.invalid("missing or ambiguous Office Desktop catalog")
            }
            return try LisaDesktopCatalog.read(volume.data(for: catalog))
        }
        let initial = try objects(data)
        guard parentEntryID > 0, parentEntryID <= initial.count else {
            throw LisaError.invalid("Office Desktop destination is missing")
        }
        let destinationID = initial[parentEntryID - 1].id
        var result = data
        for snapshot in snapshots {
            let current = try objects(result)
            guard let index = current.firstIndex(where: { $0.id == destinationID }) else {
                throw LisaError.invalid("Office Desktop destination disappeared")
            }
            result = try addingDesktopDocument(snapshot, to: result, parentEntryID: index + 1)
        }
        return result
    }

    public static func snapshotDesktopDocument(in data: Data, entryID: Int) throws -> LisaDocumentSnapshot {
        let volume = try LisaVolume(data: data)
        guard [2, 3].contains(volume.version), try LisaDesktopVolume(volume: volume) != nil else {
            throw LisaError.unsupported("copying Office documents requires Lisa OS 2 or 3")
        }
        let catalogs = volume.entries.filter {
            !$0.isDirectory && $0.name.caseInsensitiveCompare("{!CATALOG}") == .orderedSame
        }
        guard catalogs.count == 1, let catalog = catalogs.first else {
            throw LisaError.invalid("missing or ambiguous Office Desktop catalog")
        }
        let catalogData = try volume.data(for: catalog)
        let objects = try LisaDesktopCatalog.read(catalogData)
        guard entryID > 0, entryID <= objects.count else {
            throw LisaError.invalid("Office Desktop document is missing")
        }
        let object = objects[entryID - 1]
        guard object.id > 100, object.id <= Int(Int32.max), let prefix = object.filePrefix else {
            throw LisaError.unsupported("only Office documents and stationery can be copied")
        }
        let record = try LisaDesktopCatalog.documentRecord(id: Int32(object.id), from: catalogData)
        let files = try volume.entries.filter {
            !$0.isDirectory && $0.parentID == catalog.parentID &&
                $0.name.uppercased().hasPrefix(prefix.uppercased())
        }.map { try LisaFilesystemEditing.snapshotFile(named: $0.name, from: data) }
        return LisaDocumentSnapshot(version: 1, record: record, files: files, filesystemVersion: volume.version)
    }

    public static func addingDesktopDocument(_ snapshot: LisaDocumentSnapshot, to data: Data,
                                             parentEntryID: Int) throws -> Data {
        guard snapshot.version == 1, snapshot.record.count >= 56 else {
            throw LisaError.unsupported("unsupported Office document snapshot")
        }
        let volume = try LisaVolume(data: data)
        guard [2, 3].contains(volume.version), try LisaDesktopVolume(volume: volume) != nil else {
            throw LisaError.unsupported("copying Office documents requires Lisa OS 2 or 3")
        }
        guard snapshot.filesystemVersion == nil ? volume.version == 3 : snapshot.filesystemVersion == volume.version else {
            throw LisaError.unsupported("copying documents between Lisa OS versions is not yet supported")
        }
        let catalogs = volume.entries.filter {
            !$0.isDirectory && $0.name.caseInsensitiveCompare("{!CATALOG}") == .orderedSame
        }
        guard catalogs.count == 1, let catalog = catalogs.first else {
            throw LisaError.invalid("missing or ambiguous Office Desktop catalog")
        }
        let catalogData = try volume.data(for: catalog)
        let objects = try LisaDesktopCatalog.read(catalogData)
        guard parentEntryID > 0, parentEntryID <= objects.count else {
            throw LisaError.invalid("Office Desktop destination is missing")
        }
        let parent = objects[parentEntryID - 1]
        guard parent.isContainer, parent.id > 0, parent.id <= Int(Int32.max) else {
            throw LisaError.unsupported("Office Desktop destination is not a container")
        }
        let record = Binary(bytes: snapshot.record)
        let oldID = Int(Int32(bitPattern: try record.u32(8)))
        let tool = Int(Int32(bitPattern: try record.u32(42)))
        let length = Int(Int16(bitPattern: try record.u16(4)))
        let offset = Int(Int16(bitPattern: try record.u16(6)))
        guard oldID > 100, tool >= 0, length > 0,
              let name = String(data: try record.data(offset, length), encoding: .macOSRoman) else {
            throw LisaError.invalid("invalid Office document snapshot")
        }
        guard !objects.contains(where: {
            $0.parent == parent.id && $0.name.caseInsensitiveCompare(name) == .orderedSame
        }) else { throw LisaError.invalid("an Office object with that name already exists") }
        let sourcePrefix = tool > 0 ? "{D\(oldID)T\(tool)}" : "{F\(oldID)}"
        let (updatedCatalog, newID) = try LisaDesktopCatalog.insertingDocument(
            snapshot.record, into: catalogData, parentID: Int32(parent.id))
        let targetPrefix = tool > 0 ? "{D\(newID)T\(tool)}" : "{F\(newID)}"
        var seen = Set<String>()
        var result = data
        for file in snapshot.files {
            guard file.name.uppercased().hasPrefix(sourcePrefix.uppercased()),
                  seen.insert(file.name.uppercased()).inserted else {
                throw LisaError.invalid("invalid or duplicate Office backing file")
            }
            let suffix = file.name.dropFirst(sourcePrefix.count)
            result = try LisaFilesystemEditing.addingFile(file, named: targetPrefix + suffix, to: result)
        }
        let staged = try LisaVolume(data: result)
        guard let stagedCatalog = staged.entries.first(where: { $0.name == catalog.name }) else {
            throw LisaError.invalid("Office Desktop catalog disappeared during copying")
        }
        result = try staged.replacingFileData(updatedCatalog, for: stagedCatalog)
        let verified = try LisaVolume(data: result)
        guard let desktop = try LisaDesktopVolume(volume: verified),
              desktop.entries.contains(where: { $0.name == name }) else {
            throw LisaError.invalid("copied Office document did not verify")
        }
        return result
    }

    public static func deletingDesktopDocument(in data: Data, entryID: Int) throws -> Data {
        let volume = try LisaVolume(data: data)
        guard [2, 3].contains(volume.version) else {
            throw LisaError.unsupported("Office document deletion requires Lisa OS 2 or 3")
        }
        guard try LisaDesktopVolume(volume: volume) != nil else {
            throw LisaError.invalid("missing Office Desktop")
        }
        let catalogs = volume.entries.filter {
            !$0.isDirectory && $0.name.caseInsensitiveCompare("{!CATALOG}") == .orderedSame
        }
        guard catalogs.count == 1, let catalog = catalogs.first else {
            throw LisaError.invalid("missing or ambiguous Office Desktop catalog")
        }
        let catalogData = try volume.data(for: catalog)
        let objects = try LisaDesktopCatalog.read(catalogData)
        guard entryID > 0, entryID <= objects.count else {
            throw LisaError.invalid("Office Desktop document is missing")
        }
        let object = objects[entryID - 1]
        guard (object.kind == 4 || object.kind == 5), object.id > 100,
              object.id <= Int(Int32.max), let prefix = object.filePrefix else {
            throw LisaError.unsupported("only Office documents and stationery can be deleted")
        }
        let updatedCatalog = try LisaDesktopCatalog.deletingDocument(id: Int32(object.id), from: catalogData)
        let backingFiles = volume.entries.filter {
            !$0.isDirectory && $0.parentID == catalog.parentID &&
                $0.name.uppercased().hasPrefix(prefix.uppercased())
        }
        var result = try volume.replacingFileData(updatedCatalog, for: catalog)
        for file in backingFiles {
            result = try LisaFilesystemEditing.deletingFile(named: file.name, from: result)
        }
        let updated = try LisaVolume(data: result)
        guard try LisaDesktopVolume(volume: updated) != nil,
              let updatedEntry = updated.entries.first(where: { $0.name == catalog.name }),
              try !LisaDesktopCatalog.read(updated.data(for: updatedEntry)).contains(where: { $0.id == object.id }),
              !updated.entries.contains(where: { file in backingFiles.contains(where: { $0.name == file.name }) }) else {
            throw LisaError.invalid("could not validate the updated Office Desktop")
        }
        return result
    }
}
