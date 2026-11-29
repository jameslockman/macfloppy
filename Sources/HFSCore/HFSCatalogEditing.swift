import Foundation

public extension HFSVolume {
    /// Renames the volume in a copy, including its HFS root catalog records.
    func renamingVolume(_ name: String, modifiedAt: Date = Date()) throws -> Data {
        guard (fileSystem == .hfs ? supportsForkReplacement && cleanlyUnmounted : supportsMFSForkReplacement),
              try Binary(bytes: sectorData).u16(1034) & 0x8080 == 0 else {
            throw HFSError.unsupported("volume renaming requires an unlocked, untagged image and clean HFS volume")
        }
        let newName = try HFSName(name)
        guard newName.bytes.count <= 27 else {
            throw HFSError.unsupported("volume name must be at most 27 Mac Roman bytes")
        }
        if newName.value == volumeName { return try container.replacingSectors(with: sectorData) }
        if fileSystem == .mfs {
            let image = try renamingMFSVolume(newName, modifiedAt: modifiedAt)
            let checked = try HFSVolume(data: image)
            guard checked.volumeName == newName.value, try checked.entry(id: 2).name == newName.value else {
                throw HFSError.invalid("MFS volume rename verification failed")
            }
            return image
        }
        try validateWriteAllocation()
        let reader = Binary(bytes: sectorData)
        let catalog = try Self.read(sectorData, extents: catalogExtents, size: Int(reader.u32(1170)),
                                    blockSize: allocationBlockSize, allocationStart: allocationStart)
        try HFSBTreeWriter.validate(catalog, kind: .catalog)
        var rows = try BTree(data: catalog).records.map(\.bytes)
        try validateCatalogThreads(rows)
        for index in rows.indices {
            let r = Binary(bytes: rows[index])
            let body = (Int(try r.u8(0)) + 2) & ~1
            let type = try r.u8(body)
            if type == 1, try r.u32(body + 6) == 2 {
                var key = Data(repeating: 0, count: (8 + newName.bytes.count) & ~1)
                key[0] = UInt8(6 + newName.bytes.count)
                key.put32(1, at: 2)
                key[6] = UInt8(newName.bytes.count)
                key.replaceSubrange(7..<(7 + newName.bytes.count), with: newName.bytes)
                rows[index] = key + rows[index].subdata(in: body..<rows[index].count)
            } else if type == 3, try r.u32(2) == 2 {
                rows[index].replaceSubrange((body + 14)..<(body + 46), with: Data(repeating: 0, count: 32))
                rows[index][body + 14] = UInt8(newName.bytes.count)
                rows[index].replaceSubrange((body + 15)..<(body + 15 + newName.bytes.count), with: newName.bytes)
            }
        }
        let result = try rebuildingCatalog(rows, modifiedAt: modifiedAt, volumeName: newName)
        let checked = try HFSVolume(data: result)
        guard checked.volumeName == newName.value, try checked.entry(id: 2).name == newName.value else {
            throw HFSError.invalid("HFS volume rename verification failed")
        }
        for original in entries where original.id != 2 {
            let copy = try checked.entry(id: original.id)
            guard copy.name == original.name, copy.parentID == original.parentID,
                  copy.isDirectory == original.isDirectory, copy.finderInfo == original.finderInfo, copy.createdAt == original.createdAt,
                  copy.modifiedAt == original.modifiedAt, copy.isLocked == original.isLocked else {
                throw HFSError.invalid("volume rename changed an existing entry")
            }
            if !original.isDirectory {
                guard try checked.data(for: copy) == data(for: original),
                      try checked.data(for: copy, fork: .resource) == data(for: original, fork: .resource) else {
                    throw HFSError.invalid("volume rename changed an existing file")
                }
            }
        }
        return result
    }

    /// Renames and/or moves one item in a copy, preserving its ID, forks and FinderInfo.
    func changingItem(id: UInt32, name: String? = nil, parentID: UInt32? = nil,
                      modifiedAt: Date = Date()) throws -> Data {
        if fileSystem == .mfs {
            return try changingMFSItem(id: id, name: name, parentID: parentID, modifiedAt: modifiedAt)
        }
        guard supportsForkReplacement, cleanlyUnmounted,
              try Binary(bytes: sectorData).u16(1034) & 0x8080 == 0 else {
            throw HFSError.unsupported("item edits require a clean, unlocked, untagged image")
        }
        let item = try entry(id: id)
        guard id != 2 else { throw HFSError.unsupported("the disk root cannot be renamed or moved") }
        let destination = try entry(id: parentID ?? item.parentID)
        guard destination.isDirectory else { throw HFSError.unsupported("destination must be a folder") }
        var ancestor = destination.id
        while ancestor != 2 {
            guard ancestor != id else { throw HFSError.unsupported("a folder cannot be moved into itself or its descendants") }
            ancestor = try entry(id: ancestor).parentID
        }
        let newName = try HFSName(name ?? item.name)
        for sibling in entries where sibling.parentID == destination.id && sibling.id != id {
            guard try HFSName(sibling.name).sortKey != newName.sortKey else {
                throw HFSError.unsupported("an item with that name already exists in the destination")
            }
        }
        try validateWriteAllocation()
        let reader = Binary(bytes: sectorData)
        let catalog = try Self.read(sectorData, extents: catalogExtents, size: Int(reader.u32(1170)),
                                    blockSize: allocationBlockSize, allocationStart: allocationStart)
        let overflowExtents = try Self.extents(reader, at: 1158, blocks: totalAllocationBlocks)
        let overflowTree = try Self.read(sectorData, extents: overflowExtents, size: Int(reader.u32(1154)),
                                         blockSize: allocationBlockSize, allocationStart: allocationStart)
        try HFSBTreeWriter.validate(catalog, kind: .catalog)
        try HFSBTreeWriter.validate(overflowTree, kind: .extents)
        var rows = try BTree(data: catalog).records.map(\.bytes)
        try validateCatalogThreads(rows)
        let timestamp = try insertionTimestamp(modifiedAt)
        let childCounts = Dictionary(grouping: entries.filter { $0.id != 2 }, by: \.parentID).mapValues(\.count)
        let affectedParents: Set<UInt32> = [item.parentID, destination.id]
        if item.name == newName.value && item.parentID == destination.id {
            return try container.replacingSectors(with: sectorData)
        }
        for index in rows.indices {
            let r = Binary(bytes: rows[index])
            let body = (Int(try r.u8(0)) + 2) & ~1
            let type = try r.u8(body)
            if type == 1 || type == 2 {
                let rowID = try r.u32(body + (type == 1 ? 6 : 20))
                if rowID == id {
                    guard try type == 1 || r.u8(body + 2) & 1 == 0 else {
                        throw HFSError.unsupported("locked files cannot be renamed or moved")
                    }
                    var key = Data(repeating: 0, count: (8 + newName.bytes.count) & ~1)
                    key[0] = UInt8(6 + newName.bytes.count)
                    key.put32(destination.id, at: 2)
                    key[6] = UInt8(newName.bytes.count)
                    key.replaceSubrange(7..<(7 + newName.bytes.count), with: newName.bytes)
                    rows[index] = key + rows[index].subdata(in: body..<rows[index].count)
                }
                if type == 1 {
                    guard try r.u16(body + 4) == childCounts[rowID, default: 0] else {
                        throw HFSError.invalid("directory valence disagrees with catalog")
                    }
                    if affectedParents.contains(rowID) {
                        var count = childCounts[rowID, default: 0]
                        if destination.id != item.parentID {
                            if rowID == item.parentID { count -= 1 }
                            if rowID == destination.id { count += 1 }
                        }
                        guard count >= 0, count <= Int(UInt16.max) else { throw HFSError.unsupported("destination folder is full") }
                        rows[index].put16(UInt16(count), at: body + 4)
                        rows[index].put32(timestamp, at: body + 14)
                    }
                }
            } else if (type == 3 || type == 4), try r.u32(2) == id {
                rows[index].put32(destination.id, at: body + 10)
                rows[index].replaceSubrange((body + 14)..<(body + 46), with: Data(repeating: 0, count: 32))
                rows[index][body + 14] = UInt8(newName.bytes.count)
                rows[index].replaceSubrange((body + 15)..<(body + 15 + newName.bytes.count), with: newName.bytes)
            }
        }
        let wrapped = try rebuildingCatalog(rows, modifiedAt: modifiedAt)
        let checked = try HFSVolume(data: wrapped)
        guard checked.entries.count == entries.count else { throw HFSError.invalid("catalog entry count changed") }
        for original in entries {
            let copy = try checked.entry(id: original.id)
            guard copy.name == (original.id == id ? newName.value : original.name),
                  copy.parentID == (original.id == id ? destination.id : original.parentID),
                  copy.finderInfo == original.finderInfo, copy.createdAt == original.createdAt,
                  copy.modifiedAt == (affectedParents.contains(original.id)
                      ? Date(timeIntervalSince1970: Double(timestamp) - 2_082_844_800) : original.modifiedAt) else {
                throw HFSError.invalid("item edit metadata verification failed")
            }
            if !original.isDirectory {
                guard try checked.data(for: copy) == data(for: original),
                      try checked.data(for: copy, fork: .resource) == data(for: original, fork: .resource) else {
                    throw HFSError.invalid("item edit changed file forks")
                }
            }
        }
        return try checked.updatingHFSApplicationLocation(item, name: newName,
                                                           parentID: destination.id, modifiedAt: modifiedAt) ?? wrapped
    }

    func addingFolder(name: String, to parentID: UInt32 = 2, modifiedAt: Date = Date(),
                      finderInfo: Data = Data(repeating: 0, count: 32),
                      createdAt: Date? = nil, folderModifiedAt: Date? = nil,
                      parentModifiedAt: Date? = nil) throws -> Data {
        if fileSystem == .mfs {
            guard finderInfo == Data(repeating: 0, count: 32) else {
                throw HFSError.unsupported("MFS folder metadata import is not supported")
            }
            return try addingMFSFolder(name: name, to: parentID, modifiedAt: modifiedAt,
                                       createdAt: createdAt, folderModifiedAt: folderModifiedAt)
        }
        let reader = Binary(bytes: sectorData)
        guard supportsForkReplacement, cleanlyUnmounted, try reader.u16(1034) & 0x8080 == 0 else {
            throw HFSError.unsupported("folder creation requires a clean, unlocked, untagged image")
        }
        let parent = try entry(id: parentID)
        guard parent.isDirectory else { throw HFSError.unsupported("parent must be a folder") }
        let name = try HFSName(name)
        for sibling in entries where sibling.parentID == parentID {
            guard try HFSName(sibling.name).sortKey != name.sortKey else {
                throw HFSError.unsupported("an item with that name already exists")
            }
        }
        try validateWriteAllocation()
        let id = try reader.u32(1054)
        guard id >= 16, id > (entries.map(\.id).max() ?? 2), id < UInt32.max else {
            throw HFSError.invalid("invalid or exhausted next catalog ID")
        }
        let parentTimestamp = try insertionTimestamp(parentModifiedAt ?? modifiedAt)
        guard finderInfo.count == 32 else { throw HFSError.invalid("invalid folder FinderInfo") }
        let created = try insertionTimestamp(createdAt ?? modifiedAt)
        let folderModified = try insertionTimestamp(folderModifiedAt ?? modifiedAt)
        let tree = try Self.read(sectorData, extents: catalogExtents, size: Int(reader.u32(1170)),
                                blockSize: allocationBlockSize, allocationStart: allocationStart)
        try HFSBTreeWriter.validate(tree, kind: .catalog)
        var rows = try BTree(data: tree).records.map(\.bytes)
        try validateCatalogThreads(rows)
        let counts = Dictionary(grouping: entries.filter { $0.id != 2 }, by: \.parentID).mapValues(\.count)
        for index in rows.indices {
            let r = Binary(bytes: rows[index])
            let body = (Int(try r.u8(0)) + 2) & ~1
            if try r.u8(body) == 1 {
                let owner = try r.u32(body + 6)
                guard try r.u16(body + 4) == counts[owner, default: 0] else {
                    throw HFSError.invalid("directory valence disagrees with catalog")
                }
                if owner == parentID {
                    let count = counts[owner, default: 0] + 1
                    guard count <= Int(UInt16.max) else { throw HFSError.unsupported("parent folder is full") }
                    rows[index].put16(UInt16(count), at: body + 4)
                    rows[index].put32(parentTimestamp, at: body + 14)
                }
            }
        }
        var key = Data(repeating: 0, count: (8 + name.bytes.count) & ~1)
        key[0] = UInt8(6 + name.bytes.count)
        key.put32(parentID, at: 2)
        key[6] = UInt8(name.bytes.count)
        key.replaceSubrange(7..<(7 + name.bytes.count), with: name.bytes)
        var body = Data(repeating: 0, count: 70)
        body[0] = 1
        body.put32(id, at: 6)
        body.put32(created, at: 10)
        body.put32(folderModified, at: 14)
        body.replaceSubrange(22..<54, with: finderInfo)
        rows.append(key + body)
        var thread = Data(repeating: 0, count: 54)
        thread[0] = 6
        thread.put32(id, at: 2)
        thread[8] = 3
        thread.put32(parentID, at: 18)
        thread[22] = UInt8(name.bytes.count)
        thread.replaceSubrange(23..<(23 + name.bytes.count), with: name.bytes)
        rows.append(thread)
        let result = try rebuildingCatalog(rows, modifiedAt: modifiedAt, nextID: id + 1)
        let checked = try HFSVolume(data: result)
        let added = try checked.entry(id: id)
        guard checked.entries.count == entries.count + 1, added.isDirectory,
              added.name == name.value, added.parentID == parentID, added.finderInfo == finderInfo,
              added.createdAt == Date(timeIntervalSince1970: Double(created) - 2_082_844_800),
              added.modifiedAt == Date(timeIntervalSince1970: Double(folderModified) - 2_082_844_800) else {
            throw HFSError.invalid("new folder verification failed")
        }
        for original in entries {
            let copy = try checked.entry(id: original.id)
            guard copy.name == original.name, copy.parentID == original.parentID,
                  copy.finderInfo == original.finderInfo, copy.createdAt == original.createdAt,
                  copy.modifiedAt == (original.id == parentID
                      ? Date(timeIntervalSince1970: Double(parentTimestamp) - 2_082_844_800) : original.modifiedAt) else {
                throw HFSError.invalid("folder creation changed existing metadata")
            }
            if !original.isDirectory {
                guard try checked.data(for: copy) == data(for: original),
                      try checked.data(for: copy, fork: .resource) == data(for: original, fork: .resource) else {
                    throw HFSError.invalid("folder creation changed file forks")
                }
            }
        }
        return result
    }

    /// Deletes selected items and descendants atomically from a copy.
    func deletingItems(ids: [UInt32], modifiedAt: Date = Date()) throws -> Data {
        if fileSystem == .mfs { return try deletingMFSFiles(ids: ids) }
        guard !ids.isEmpty, Set(ids).count == ids.count, !ids.contains(2) else {
            throw HFSError.invalid("choose distinct non-root items to delete")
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
        var current = self
        var result: Data?
        for item in roots {
            let image = try current.deletingItem(id: item.id, modifiedAt: modifiedAt)
            current = try HFSVolume(data: image)
            result = image
        }
        guard let result else { throw HFSError.invalid("no items deleted") }
        return result
    }

    /// Deletes an item and its descendants from a copy, reclaiming both forks.
    func deletingItem(id: UInt32, modifiedAt: Date = Date()) throws -> Data {
        if fileSystem == .mfs { return try deletingMFSFiles(ids: [id]) }
        let reader = Binary(bytes: sectorData)
        guard supportsForkReplacement, cleanlyUnmounted, try reader.u16(1034) & 0x8080 == 0 else {
            throw HFSError.unsupported("deletion requires a clean, unlocked, untagged image")
        }
        let item = try entry(id: id)
        guard id != 2 else { throw HFSError.unsupported("the disk root cannot be deleted") }
        try validateWriteAllocation()
        let timestamp = try insertionTimestamp(modifiedAt)
        let tree = try Self.read(sectorData, extents: catalogExtents, size: Int(reader.u32(1170)),
                                 blockSize: allocationBlockSize, allocationStart: allocationStart)
        try HFSBTreeWriter.validate(tree, kind: .catalog)
        let originalRows = try BTree(data: tree).records.map(\.bytes)
        try validateCatalogThreads(originalRows)
        var removed: Set<UInt32> = [id]
        var frontier = [id]
        let children = Dictionary(grouping: entries.filter { $0.id != 2 }, by: \.parentID)
        while let parent = frontier.popLast() {
            for child in children[parent, default: []] where removed.insert(child.id).inserted {
                frontier.append(child.id)
            }
        }
        var rows: [Data] = []
        for var row in originalRows {
            let r = Binary(bytes: row)
            let body = (Int(try r.u8(0)) + 2) & ~1
            let type = try r.u8(body)
            if type == 1 || type == 2 {
                let owner = try r.u32(body + (type == 1 ? 6 : 20))
                if type == 1 {
                    let count = children[owner, default: []].count
                    guard try r.u16(body + 4) == count else {
                        throw HFSError.invalid("directory valence disagrees with catalog")
                    }
                    if owner == item.parentID {
                        guard count > 0 else { throw HFSError.invalid("invalid parent valence") }
                        row.put16(UInt16(count - 1), at: body + 4)
                        row.put32(timestamp, at: body + 14)
                    }
                }
                if removed.contains(owner) {
                    if type == 2, try r.u8(body + 2) & 1 != 0 {
                        throw HFSError.unsupported("locked files cannot be deleted")
                    }
                    continue
                }
            } else if (type == 3 || type == 4), removed.contains(try r.u32(2)) {
                continue
            }
            rows.append(row)
        }
        let result = try rebuildingCatalog(rows, modifiedAt: modifiedAt, removing: removed)
        let checked = try HFSVolume(data: result)
        guard checked.entries.count == entries.count - removed.count else {
            throw HFSError.invalid("deleted entry count differs")
        }
        for original in entries where !removed.contains(original.id) {
            let copy = try checked.entry(id: original.id)
            guard copy.name == original.name, copy.parentID == original.parentID,
                  copy.finderInfo == original.finderInfo, copy.createdAt == original.createdAt,
                  copy.modifiedAt == (original.id == item.parentID
                    ? Date(timeIntervalSince1970: Double(timestamp) - 2_082_844_800) : original.modifiedAt) else {
                throw HFSError.invalid("deletion changed existing metadata")
            }
            if !original.isDirectory {
                guard try checked.data(for: copy) == data(for: original),
                      try checked.data(for: copy, fork: .resource) == data(for: original, fork: .resource) else {
                    throw HFSError.invalid("deletion changed surviving file forks")
                }
            }
        }
        return try checked.removingHFSApplicationLocations(entries.filter { removed.contains($0.id) },
                                                            modifiedAt: modifiedAt) ?? result
    }
}

extension HFSVolume {
    func resizingHFSResourceFork(id: UInt32, with replacement: Data, modifiedAt: Date) throws -> Data {
        let reader = Binary(bytes: sectorData)
        guard fileSystem == .hfs, supportsForkReplacement, cleanlyUnmounted,
              try reader.u16(1034) & 0x8080 == 0 else {
            throw HFSError.unsupported("fork resizing requires a clean, unlocked, untagged HFS image")
        }
        let item = try entry(id: id)
        guard !item.isDirectory, !item.isLocked else {
            throw HFSError.unsupported("fork resizing requires an unlocked file")
        }
        guard replacement.count <= sectorData.count else {
            throw HFSError.unsupported("replacement fork exceeds image capacity")
        }
        try validateWriteAllocation()
        let catalog = try Self.read(sectorData, extents: catalogExtents, size: Int(reader.u32(1170)),
                                    blockSize: allocationBlockSize, allocationStart: allocationStart)
        try HFSBTreeWriter.validate(catalog, kind: .catalog)
        let rows = try BTree(data: catalog).records.map(\.bytes)
        try validateCatalogThreads(rows)
        let result = try rebuildingCatalog(rows, modifiedAt: modifiedAt, replacingResource: (id, replacement))
        let checked = try HFSVolume(data: result)
        let timestamp = try insertionTimestamp(modifiedAt)
        guard checked.entries.count == entries.count else { throw HFSError.invalid("fork resizing changed catalog entries") }
        for original in entries {
            let copy = try checked.entry(id: original.id)
            guard copy.name == original.name, copy.parentID == original.parentID,
                  copy.isDirectory == original.isDirectory, copy.isLocked == original.isLocked,
                  copy.finderInfo == original.finderInfo, copy.createdAt == original.createdAt,
                  copy.modifiedAt == (original.id == id
                    ? Date(timeIntervalSince1970: Double(timestamp) - 2_082_844_800) : original.modifiedAt) else {
                throw HFSError.invalid("fork resizing changed unrelated catalog metadata")
            }
            if !original.isDirectory {
                guard try checked.data(for: copy) == data(for: original),
                      try checked.data(for: copy, fork: .resource) ==
                        (original.id == id ? replacement : data(for: original, fork: .resource)) else {
                    throw HFSError.invalid("fork resizing changed another file or fork")
                }
            }
        }
        return result
    }

    private func rebuildingCatalog(_ rows: [Data], modifiedAt: Date, nextID: UInt32? = nil,
                                   removing removed: Set<UInt32> = [], volumeName: HFSName? = nil,
                                   replacingResource replacement: (id: UInt32, data: Data)? = nil) throws -> Data {
        let reader = Binary(bytes: sectorData)
        let timestamp = try insertionTimestamp(modifiedAt)
        let catalog = try Self.read(sectorData, extents: catalogExtents, size: Int(reader.u32(1170)),
                                    blockSize: allocationBlockSize, allocationStart: allocationStart)
        let overflowExtents = try Self.extents(reader, at: 1158, blocks: totalAllocationBlocks)
        let overflowTree = try Self.read(sectorData, extents: overflowExtents, size: Int(reader.u32(1154)),
                                         blockSize: allocationBlockSize, allocationStart: allocationStart)
        try HFSBTreeWriter.validate(overflowTree, kind: .extents)
        let newCatalog = try HFSBTreeWriter.build(rows, kind: .catalog, template: catalog, blockSize: allocationBlockSize)
        let oldOverflowRows = try BTree(data: overflowTree).records.map(\.bytes).filter {
            let record = Binary(bytes: $0)
            let id = try record.u32(2)
            let fork = try record.u8(1)
            let isReplacedFork = id == replacement?.id && fork == 255
            return id != 4 && !removed.contains(id) && !isReplacedFork
        }
        var free = (0..<totalAllocationBlocks).map {
            sectorData[bitmapStart + $0 / 8] & UInt8(0x80 >> ($0 % 8)) == 0
        }
        for extent in catalogExtents + overflowExtents {
            for block in extent.start..<(extent.start + extent.count) { free[block] = true }
        }
        for file in entries where removed.contains(file.id) && !file.isDirectory {
            for resource in [false, true] {
                let extents = try Self.resolve(resource ? file.resourceExtents : file.dataExtents,
                                               id: file.id, resource: resource,
                                               size: resource ? file.resourceAllocatedSize : file.dataAllocatedSize,
                                               blockSize: allocationBlockSize, overflow: overflow)
                for extent in extents {
                    for block in extent.start..<(extent.start + extent.count) { free[block] = true }
                }
            }
        }
        if let replacement {
            let file = try entry(id: replacement.id)
            let extents = try Self.resolve(file.resourceExtents, id: file.id, resource: true,
                                           size: file.resourceAllocatedSize, blockSize: allocationBlockSize,
                                           overflow: overflow)
            for extent in extents {
                for block in extent.start..<(extent.start + extent.count) { free[block] = true }
            }
        }
        var reservation = try HFSBTreeWriter.build(oldOverflowRows, kind: .extents,
                                                   template: overflowTree, blockSize: allocationBlockSize).count
        while reservation <= totalAllocationBlocks * allocationBlockSize {
            var allocator = InsertionAllocator(free: free)
            let newOverflowExtents = try allocator.take(reservation / allocationBlockSize, limit: 3)
            let newCatalogExtents = try allocator.take(newCatalog.count / allocationBlockSize)
            var finalCatalog = newCatalog
            var replacementExtents: [Extent] = []
            if let replacement {
                replacementExtents = try allocator.take((replacement.data.count + allocationBlockSize - 1) / allocationBlockSize)
                var updatedRows = rows
                var found = false
                for index in updatedRows.indices {
                    let row = Binary(bytes: updatedRows[index])
                    let body = (Int(try row.u8(0)) + 2) & ~1
                    if try row.u8(body) == 2, try row.u32(body + 20) == replacement.id {
                        updatedRows[index].put32(UInt32(replacement.data.count), at: body + 36)
                        updatedRows[index].put32(UInt32(replacementExtents.reduce(0) { $0 + $1.count } * allocationBlockSize),
                                                 at: body + 40)
                        updatedRows[index].put32(timestamp, at: body + 48)
                        putExtents(replacementExtents, at: body + 86, in: &updatedRows[index])
                        found = true
                        break
                    }
                }
                guard found else { throw HFSError.notFound(replacement.id) }
                finalCatalog = try HFSBTreeWriter.build(updatedRows, kind: .catalog, template: catalog,
                                                        blockSize: allocationBlockSize)
                guard finalCatalog.count == newCatalog.count else {
                    throw HFSError.invalid("catalog allocation changed unexpectedly")
                }
            }
            let newOverflow = try HFSBTreeWriter.build(
                oldOverflowRows + overflowRecords(newCatalogExtents, id: 4, resource: false)
                    + (replacement.map { overflowRecords(replacementExtents, id: $0.id, resource: true) } ?? []),
                kind: .extents, template: overflowTree, blockSize: allocationBlockSize, minimumBytes: reservation)
            if newOverflow.count > reservation { reservation = newOverflow.count; continue }
            var result = sectorData
            store(finalCatalog, in: newCatalogExtents, image: &result)
            store(newOverflow, in: newOverflowExtents, image: &result)
            if let replacement { store(replacement.data, in: replacementExtents, image: &result) }
            for block in 0..<totalAllocationBlocks {
                let mask = UInt8(0x80 >> (block % 8))
                if allocator.free[block] { result[bitmapStart + block / 8] &= ~mask }
                else { result[bitmapStart + block / 8] |= mask }
            }
            result.put16(UInt16(allocator.free.filter { $0 }.count), at: 1058)
            result.put16(0, at: 1040)
            result.put32(timestamp, at: 1030)
            result.put32(try reader.u32(1094) &+ 1, at: 1094)
            var rootFiles = 0
            var rootFolders = 0
            var folders = 0
            var files = 0
            for row in rows {
                let r = Binary(bytes: row)
                let body = (Int(try r.u8(0)) + 2) & ~1
                let type = try r.u8(body)
                if type == 1 { folders += 1 }
                if type == 2 { files += 1 }
                if try r.u32(2) == 2 {
                    if type == 1 { rootFolders += 1 }
                    if type == 2 { rootFiles += 1 }
                }
            }
            guard rootFiles <= Int(UInt16.max), rootFolders <= Int(UInt16.max) else {
                throw HFSError.unsupported("root directory is full")
            }
            result.put16(UInt16(rootFiles), at: 1036)
            result.put16(UInt16(rootFolders), at: 1106)
            result.put32(UInt32(folders - 1), at: 1112)
            result.put32(UInt32(files), at: 1108)
            if let nextID { result.put32(nextID, at: 1054) }
            result.put32(UInt32(newCatalog.count), at: 1170)
            putExtents(newCatalogExtents, at: 1174, in: &result)
            result.put32(UInt32(newOverflow.count), at: 1154)
            putExtents(newOverflowExtents, at: 1158, in: &result)
            if let volumeName {
                result.replaceSubrange(1060..<1088, with: Data(repeating: 0, count: 28))
                result[1060] = UInt8(volumeName.bytes.count)
                result.replaceSubrange(1061..<(1061 + volumeName.bytes.count), with: volumeName.bytes)
            }
            if try reader.u16(result.count - 1024) == 0x4244 {
                result.replaceSubrange((result.count - 1024)..<(result.count - 512), with: result.subdata(in: 1024..<1536))
            }
            let wrapped = try container.replacingSectors(with: result)
            let checked = try HFSVolume(data: wrapped)
            try checked.validateWriteAllocation()
            try checked.validateCatalogThreads(BTree(data: finalCatalog).records.map(\.bytes))
            return wrapped
        }
        throw HFSError.unsupported("not enough space for updated HFS catalog")
    }
}

extension HFSVolume {
    func validateCatalogThreads(_ rows: [Data]) throws {
        var directories = Set<UInt32>()
        var files = Set<UInt32>()
        var requiredFiles = Set<UInt32>()
        for row in rows {
            let r = Binary(bytes: row)
            let body = (Int(try r.u8(0)) + 2) & ~1
            let type = try r.u8(body)
            if type == 2, try r.u8(body + 2) & 2 != 0 { requiredFiles.insert(try r.u32(body + 20)) }
            if type == 3 || type == 4 {
                _ = try r.range(body, 46)
                let id = try r.u32(2)
                let owner = try entry(id: id)
                guard try r.u8(6) == 0, owner.isDirectory == (type == 3),
                      try r.u32(body + 10) == owner.parentID,
                      try r.name(body + 14, maximum: 31) == owner.name else {
                    throw HFSError.invalid("catalog thread disagrees with its entry")
                }
                if type == 3 { directories.insert(id) } else { files.insert(id) }
            }
        }
        guard directories == Set(entries.filter(\.isDirectory).map(\.id)), files == requiredFiles else {
            throw HFSError.invalid("missing or inconsistent catalog threads")
        }
    }
}
