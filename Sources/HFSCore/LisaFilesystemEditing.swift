import Foundation

// These operations are deliberately internal until Desktop and filesystem edits
// can be committed together and verified by Lisa OS.
enum LisaFilesystemEditing {
    struct FileSnapshot: Codable, Sendable {
        let name: String
        let contents: Data
        let hint: Data
        let catalogRecord: Data
        let filesystemVersion: Int?

        init(name: String, contents: Data, hint: Data, catalogRecord: Data, filesystemVersion: Int? = nil) {
            self.name = name
            self.contents = contents
            self.hint = hint
            self.catalogRecord = catalogRecord
            self.filesystemVersion = filesystemVersion
        }
    }

    private struct CatalogNode {
        let pages: [Int]
        let data: Data
        let records: [Data]
        let flatSlots: [Int]?
        let rootHint: Int?
    }

    private static func catalogNode(in image: DiskImage) throws -> CatalogNode {
        let disk = Binary(bytes: image.sectors)
        let tags = Binary(bytes: image.tags)
        let base = Int(try disk.u16(14))
        let mddf = base * 512
        if try disk.u16(mddf) == 15 {
            return try flatCatalog(in: image, base: base)
        }
        let root = Int(try disk.u32(mddf + 302))
        let depth = try disk.u16(mddf + 306)
        guard depth == 1, root > 0 else {
            throw LisaError.unsupported("editing a multi-level Lisa filesystem catalog")
        }
        var catalogPages: [Int] = []
        var page = root
        var previous = 0x7ff
        for index in 0..<4 {
            guard page > 0, page < 800 - base, !catalogPages.contains(page) else {
                throw LisaError.invalid("invalid Lisa filesystem catalog page")
            }
            let tag = (base + page) * 12
            guard try tags.u16(tag + 4) == 4, try tags.u16(tag + 6) == index,
                  try Int(tags.u16(tag + 10) & 0x7ff) == previous else {
                throw LisaError.invalid("invalid Lisa filesystem catalog labels")
            }
            catalogPages.append(page)
            previous = page
            page = Int(try tags.u16(tag + 8) & 0x7ff)
        }
        guard page == 0x7ff else {
            throw LisaError.unsupported("linked Lisa filesystem catalog nodes")
        }
        var node = Data()
        for page in catalogPages {
            node.append(try disk.data((base + page) * 512, 512))
        }
        let catalog = Binary(bytes: node)
        let count = Int(try catalog.u16(2036))
        guard count > 0, count < 256, try catalog.u8(2046) == 0,
              try catalog.u32(2038) == UInt32.max,
              try catalog.u32(2042) == UInt32.max else {
            throw LisaError.unsupported("editing linked or invalid Lisa filesystem catalog")
        }
        var records: [Data] = []
        for index in 0..<count {
            let start = Int(try catalog.u16(2034 - index * 2))
            let end = Int(try catalog.u16(2032 - index * 2))
            guard end > start, end <= 2034 - count * 2 else {
                throw LisaError.invalid("invalid Lisa filesystem catalog offsets")
            }
            records.append(try catalog.data(start, end - start))
        }
        return CatalogNode(pages: catalogPages, data: node, records: records, flatSlots: nil, rootHint: nil)
    }

    private static func flatHash(_ name: [UInt8], count: Int) -> Int {
        let upper = name.map { (0x61...0x7a).contains($0) ? Int($0 - 32) : Int($0) }
        var value = upper[0] * (upper[upper.count - 1] + 1)
        if upper.count >= 3 {
            for index in stride(from: upper.count - 3, through: 0, by: -1) {
                value += upper[index + 1] * (upper[index + 2] + 1)
            }
        }
        return value % count
    }

    private static func flatCatalog(in image: DiskImage, base: Int) throws -> CatalogNode {
        let disk = Binary(bytes: image.sectors)
        let tags = Binary(bytes: image.tags)
        let mddf = base * 512
        let packing = Int(try disk.u16(mddf + 152))
        let list = Int(try disk.u32(mddf + 148))
        let count = Int(try disk.u16(mddf + 160))
        guard base > 0, base < 800, packing > 4, packing <= 36,
              list > 0, list < 800 - base, count > 5, count <= Int(Int16.max),
              count <= packing * Int(try disk.u16(mddf + 154)),
              try disk.u16(mddf + 276) == 128 else {
            throw LisaError.unsupported("unsupported Lisa OS 2 catalog geometry")
        }
        let rootSlot = (base + list) * 512 + 4 * 14
        let hint = Int(try disk.u32(rootSlot))
        let size = Int(try disk.u32(rootSlot + 8))
        guard hint > 0, hint < 800 - base, size == count * 54,
              try tags.u16((base + hint) * 12 + 4) == UInt16(bitPattern: -4),
              try tags.u16((base + hint) * 12 + 6) == 0 else {
            throw LisaError.invalid("invalid Lisa OS 2 root catalog")
        }
        let leader = Binary(bytes: try disk.data((base + hint) * 512, 512))
        let pageCount = (size + 511) / 512
        let first = Int(try leader.u32(136))
        guard try leader.u32(128) == pageCount, try leader.u16(134) == 1,
              try leader.u16(140) == pageCount, first > 0,
              first + pageCount <= 800 - base, try disk.u32(rootSlot + 4) == first else {
            throw LisaError.unsupported("editing a fragmented Lisa OS 2 root catalog")
        }
        let pages = Array(first..<(first + pageCount))
        var data = Data()
        for (index, page) in pages.enumerated() {
            let tag = (base + page) * 12
            let previous = index == 0 ? 0x7ff : pages[index - 1]
            let next = index + 1 == pages.count ? 0x7ff : pages[index + 1]
            guard try tags.u16(tag + 4) == 4, try tags.u16(tag + 6) == index,
                  try tags.u16(tag + 8) & 0x7ff == next,
                  try tags.u16(tag + 10) & 0x7ff == previous else {
                throw LisaError.invalid("invalid Lisa OS 2 root catalog labels")
            }
            data.append(try disk.data((base + page) * 512, 512))
        }
        let root = Binary(bytes: data)
        var records: [Data] = []
        var slots: [Int] = []
        for index in 0..<count {
            let offset = index * 54
            let kind = try root.u8(offset + 34)
            if kind == 0 || kind == 7 { continue }
            guard kind == 3 else {
                throw LisaError.unsupported("editing Lisa OS 2 catalogs containing special entries")
            }
            let length = Int(try root.u8(offset))
            guard length > 0, length <= 32 else { throw LisaError.invalid("invalid Lisa OS 2 catalog name") }
            let name = try root.data(offset + 1, length)
            guard name.allSatisfy({ (0x20...0x7e).contains($0) }),
                  flatHash(Array(name), count: count) == index else {
                throw LisaError.unsupported("editing Lisa OS 2 catalogs with collisions or non-ASCII names")
            }
            let id = Int(try root.u16(offset + 36))
            guard id >= 5, id < count,
                  try root.data(offset + 38, 16).allSatisfy({ $0 == 0 }) else {
                throw LisaError.unsupported("unsupported Lisa OS 2 catalog file attributes")
            }
            let fileSlot = (base + list + id / packing) * 512 + id % packing * 14
            var record = Data(repeating: 0, count: 64)
            record[0] = 36
            record.replaceSubrange(3..<(3 + length), with: name)
            record[36] = 3
            record.put16(UInt16(id), at: 38)
            record.put32(try disk.u32(fileSlot + 8), at: 48)
            records.append(record)
            slots.append(index)
        }
        return CatalogNode(pages: pages, data: data, records: records, flatSlots: slots, rootHint: hint)
    }

    private static func validateFlatAllocation(_ image: DiskImage, volume: LisaVolume,
                                               catalog: CatalogNode) throws {
        guard let rootHint = catalog.rootHint else { return }
        let disk = Binary(bytes: image.sectors)
        let base = Int(try disk.u16(14))
        let mddf = base * 512
        let packing = Int(try disk.u16(mddf + 152))
        let list = Int(try disk.u32(mddf + 148))
        let listPages = Int(try disk.u16(mddf + 154))
        let count = Int(try disk.u16(mddf + 160))
        let bitmapStart = Int(try disk.u32(mddf + 136))
        let bitmapSize = Int(try disk.u32(mddf + 140))
        let bitmapPages = Int(try disk.u16(mddf + 146))
        let tags = Binary(bytes: image.tags)
        guard packing > 0, packing <= 36, count > 5, count <= Int(Int16.max), count <= packing * listPages,
              bitmapSize > 1, bitmapSize <= 800 - base, bitmapPages > 0,
              bitmapSize <= bitmapPages * 4096, bitmapStart > 0,
              bitmapStart + bitmapPages <= bitmapSize, list > 0,
              listPages > 0, list + listPages <= bitmapSize else {
            throw LisaError.invalid("invalid Lisa OS 2 allocation geometry")
        }
        let bitmap = (base + bitmapStart) * 512
        var used = Set<Int>()
        func claim(_ page: Int) throws {
            guard page > 0, page < bitmapSize,
                  image.sectors[bitmap + page / 8] & (UInt8(1) << (page % 8)) != 0,
                  used.insert(page).inserted else {
                throw LisaError.invalid("Lisa OS 2 allocation is free or shared")
            }
        }
        for page in Array(bitmapStart..<(bitmapStart + bitmapPages)) +
            Array(list..<(list + listPages)) + [rootHint] + catalog.pages {
            try claim(page)
        }
        var ids = Set<Int>()
        for record in catalog.records {
            let id = Int(try Binary(bytes: record).u16(38))
            guard ids.insert(id).inserted,
                  let entry = volume.entries.first(where: { $0.fileID == id && !$0.isDirectory }) else {
                throw LisaError.invalid("invalid or shared Lisa OS 2 file ID")
            }
            _ = try volume.data(for: entry)
            let slot = (base + list + id / packing) * 512 + id % packing * 14
            let hint = Int(try disk.u32(slot))
            try claim(hint)
            guard try tags.u16((base + hint) * 12 + 4) == UInt16(bitPattern: -Int16(id)),
                  try tags.u16((base + hint) * 12 + 6) == 0 else {
                throw LisaError.invalid("Lisa OS 2 file header label does not match the catalog")
            }
            let header = Binary(bytes: try disk.data((base + hint) * 512, 512))
            let extents = Int(try header.u16(134))
            guard extents <= 10 else { throw LisaError.unsupported("unsupported Lisa OS 2 extent map") }
            for index in 0..<extents {
                let start = Int(try header.u32(136 + index * 6))
                let length = Int(try header.u16(140 + index * 6))
                guard length > 0, start > 0, start < bitmapSize, length <= bitmapSize - start else {
                    throw LisaError.invalid("invalid Lisa OS 2 extent")
                }
                for page in start..<(start + length) { try claim(page) }
            }
        }
        for id in 5..<count {
            let slot = (base + list + id / packing) * 512 + id % packing * 14
            guard (try disk.u32(slot) != 0) == ids.contains(id) else {
                throw LisaError.invalid("Lisa OS 2 file table and catalog disagree")
            }
        }
        let firstFree = Int(try disk.u16(mddf + 158))
        guard firstFree >= 5, firstFree <= count,
              firstFree == count || !ids.contains(firstFree) else {
            throw LisaError.invalid("invalid Lisa OS 2 free file slot")
        }
        let free = (1..<bitmapSize).filter {
            image.sectors[bitmap + $0 / 8] & (UInt8(1) << ($0 % 8)) == 0
        }.count
        guard try disk.u32(mddf + 186) == free else {
            throw LisaError.invalid("Lisa OS 2 free-page count does not match bitmap")
        }
    }

    static func snapshotFile(named name: String, from data: Data) throws -> FileSnapshot {
        let image = try DiskImage(data: data)
        let volume = try LisaVolume(data: data)
        guard [2, 3].contains(volume.version), image.sectors.count == 409_600 else {
            throw LisaError.unsupported("copying Lisa filesystem metadata requires Lisa OS 2 or 3 400K")
        }
        let matching = volume.entries.filter { !$0.isDirectory && $0.parentID == 0 && $0.name == name }
        guard matching.count == 1, let file = matching.first, let id = file.fileID,
              id >= 5, id <= Int(Int16.max) else {
            throw LisaError.invalid("missing or ambiguous Lisa filesystem file")
        }
        let disk = Binary(bytes: image.sectors)
        let base = Int(try disk.u16(14))
        let mddf = base * 512
        let packing = Int(try disk.u16(mddf + 152))
        let slist = Int(try disk.u32(mddf + 148))
        guard packing > 0, try disk.u16(mddf + 162) == 1, try disk.u16(mddf + 278) == 0 else {
            throw LisaError.unsupported("unsupported Lisa file header layout")
        }
        let slot = (base + slist + id / packing) * 512 + (id % packing) * 14
        let hint = Int(try disk.u32(slot))
        guard hint > 0, hint < 800 - base,
              try Binary(bytes: image.tags).u16((base + hint) * 12 + 4) == UInt16(bitPattern: -Int16(id)),
              try Binary(bytes: image.tags).u16((base + hint) * 12 + 6) == 0 else {
            throw LisaError.invalid("Lisa file hint label does not match the file")
        }
        let hintData = try disk.data((base + hint) * 512, 512)
        let h = Binary(bytes: hintData)
        let encoded = Data(name.utf8)
        guard !encoded.isEmpty, encoded.count <= 32,
              encoded.allSatisfy({ (0x20...0x7e).contains($0) }),
              try h.u8(0) == encoded.count, try h.data(1, encoded.count) == encoded,
              try h.u8(44) == 14, try h.u8(72) == 0, try h.u8(76) == 0 else {
            throw LisaError.unsupported("copying protected, open, or unsupported Lisa files")
        }
        let node = try catalogNode(in: image)
        try validateFlatAllocation(image, volume: volume, catalog: node)
        let matches = try node.records.filter { record in
            guard record.count == 64 else { return false }
            let r = Binary(bytes: record)
            return try r.u8(36) == 3 && r.u16(38) == id
        }
        guard matches.count == 1, let record = matches.first,
              try Binary(bytes: record).u16(1) == 0,
              try Binary(bytes: record).u32(48) == file.size else {
            throw LisaError.invalid("ambiguous Lisa filesystem catalog record")
        }
        return FileSnapshot(name: name, contents: try volume.data(for: file),
                            hint: hintData, catalogRecord: record, filesystemVersion: volume.version)
    }

    static func addingFile(_ file: FileSnapshot, named name: String, to data: Data) throws -> Data {
        let image = try DiskImage(data: data)
        let volume = try LisaVolume(data: data)
        guard [2, 3].contains(volume.version), image.sectors.count == 409_600 else {
            throw LisaError.unsupported("adding files requires a Lisa OS 2 or 3 400K image")
        }
        guard file.filesystemVersion == nil ? volume.version == 3 : file.filesystemVersion == volume.version else {
            throw LisaError.unsupported("copying documents between Lisa OS versions is not yet supported")
        }
        let encoded = Data(name.utf8)
        guard !encoded.isEmpty, encoded.count <= 32,
              encoded.allSatisfy({ (0x20...0x7e).contains($0) }),
              file.hint.count == 512, file.catalogRecord.count == 64,
              file.contents.count <= image.sectors.count else {
            throw LisaError.invalid("invalid Lisa file snapshot")
        }
        let disk = Binary(bytes: image.sectors)
        let originalHint = Binary(bytes: file.hint)
        let originalRecord = Binary(bytes: file.catalogRecord)
        let originalName = Data(file.name.utf8)
        guard !originalName.isEmpty, originalName.count <= 32,
              originalName.allSatisfy({ (0x20...0x7e).contains($0) }),
              try originalHint.u8(0) == originalName.count,
              try originalHint.data(1, originalName.count) == originalName,
              try originalRecord.u8(0) == 36, try originalRecord.u16(1) == 0,
              try originalRecord.data(3, originalName.count) == originalName,
              try originalRecord.u8(3 + originalName.count) == 0,
              try originalHint.u8(44) == 14, try originalHint.u8(72) == 0,
              try originalHint.u8(76) == 0, try originalRecord.u8(36) == 3,
              try originalRecord.u32(48) == file.contents.count else {
            throw LisaError.unsupported("invalid or protected Lisa file snapshot")
        }
        let base = Int(try disk.u16(14))
        let mddf = base * 512
        let packing = Int(try disk.u16(mddf + 152))
        let slist = Int(try disk.u32(mddf + 148))
        let maxFiles = Int(try disk.u16(mddf + 160))
        let bitmapStart = Int(try disk.u32(mddf + 136))
        let bitmapSize = Int(try disk.u32(mddf + 140))
        let bitmapPages = Int(try disk.u16(mddf + 146))
        let mapOffset = Int(try disk.u16(mddf + 276))
        guard packing > 0, packing <= 36, maxFiles > 5, maxFiles <= Int(Int16.max),
              bitmapPages > 0, bitmapSize <= bitmapPages * 4096,
              bitmapStart > 0, bitmapStart + bitmapPages <= 800 - base,
              bitmapSize <= 800 - base, mapOffset == 128,
              try disk.u16(mddf + 162) == 1, try disk.u16(mddf + 278) == 0 else {
            throw LisaError.unsupported("unsupported Lisa filesystem allocation layout")
        }
        let slistPages = Int(try disk.u16(mddf + 154))
        guard slistPages > 0, maxFiles <= slistPages * packing,
              slist > 0, slist < bitmapSize, slistPages <= bitmapSize - slist else {
            throw LisaError.invalid("invalid Lisa file table location")
        }
        let catalog = try catalogNode(in: image)
        try validateFlatAllocation(image, volume: volume, catalog: catalog)
        func key(_ record: Data) throws -> [UInt8] {
            let r = Binary(bytes: record)
            guard record.count >= 40, try r.u8(0) == 36, try r.u16(1) == 0 else {
                throw LisaError.unsupported("Lisa catalog contains unsupported keys")
            }
            let bytes = try r.data(3, 33)
            guard let end = bytes.firstIndex(of: 0) else {
                throw LisaError.invalid("unterminated Lisa filesystem name")
            }
            let name = Array(bytes.prefix(end))
            guard name.allSatisfy({ (0x20...0x7e).contains($0) }) else {
                throw LisaError.unsupported("Lisa filesystem collation is not supported")
            }
            return name.map { (0x61...0x7a).contains($0) ? $0 - 0x20 : $0 }
        }
        let keys = try catalog.records.map(key)
        guard catalog.flatSlots != nil || zip(keys, keys.dropFirst()).allSatisfy({ $0.lexicographicallyPrecedes($1) }) else {
            throw LisaError.unsupported("Lisa filesystem catalog order is not supported")
        }
        let targetKey = Array(encoded).map { (0x61...0x7a).contains($0) ? $0 - 0x20 : $0 }
        guard !keys.contains(targetKey) else { throw LisaError.invalid("Lisa filesystem file already exists") }

        func slot(_ id: Int) -> Int { (base + slist + id / packing) * 512 + (id % packing) * 14 }
        let first = Int(try disk.u16(mddf + 158))
        guard first >= 5, first < maxFiles, try disk.u32(slot(first)) == 0,
              try disk.u32(slot(first) + 4) == 0, try disk.u32(slot(first) + 8) == 0 else {
            throw LisaError.unsupported("Lisa filesystem has no verified free file slot")
        }
        let bitmap = (base + bitmapStart) * 512
        func isAllocated(_ page: Int) -> Bool {
            page > 0 && page < bitmapSize &&
                image.sectors[bitmap + page / 8] & (UInt8(1) << (page % 8)) != 0
        }
        let metadataPages = Array(bitmapStart..<(bitmapStart + bitmapPages)) +
            Array(slist..<(slist + slistPages)) + catalog.pages + (catalog.rootHint.map { [$0] } ?? [])
        guard metadataPages.allSatisfy(isAllocated), Set(metadataPages).count == metadataPages.count else {
            throw LisaError.invalid("Lisa filesystem metadata is marked free")
        }
        var knownPages = Set(metadataPages)
        var knownIDs = Set<Int>()
        for record in catalog.records where try Binary(bytes: record).u8(36) == 3 {
            let id = Int(try Binary(bytes: record).u16(38))
            guard id >= 5, id < maxFiles, knownIDs.insert(id).inserted else {
                throw LisaError.invalid("invalid or shared Lisa file ID")
            }
            let hint = Int(try disk.u32(slot(id)))
            guard isAllocated(hint), knownPages.insert(hint).inserted else {
                throw LisaError.invalid("Lisa file header is free or shared")
            }
            let header = Binary(bytes: try disk.data((base + hint) * 512, 512))
            let extentCount = Int(try header.u16(mapOffset + 6))
            guard extentCount <= 10, mapOffset + 8 + extentCount * 6 <= 512 else {
                throw LisaError.unsupported("unsupported Lisa file extent map")
            }
            for extent in 0..<extentCount {
                let start = Int(try header.u32(mapOffset + 8 + extent * 6))
                let length = Int(try header.u16(mapOffset + 12 + extent * 6))
                guard length > 0, start > 0, start < bitmapSize, length <= bitmapSize - start else {
                    throw LisaError.invalid("invalid Lisa file extent")
                }
                for page in start..<(start + length) {
                    guard isAllocated(page), knownPages.insert(page).inserted else {
                        throw LisaError.invalid("Lisa file page is free or shared")
                    }
                }
            }
        }
        if catalog.flatSlots != nil {
            for id in 5..<maxFiles where try disk.u32(slot(id)) != 0 {
                guard knownIDs.contains(id) else {
                    throw LisaError.invalid("Lisa OS 2 file table contains an uncataloged file")
                }
            }
        }
        let free = (1..<bitmapSize).filter { image.sectors[bitmap + $0 / 8] & (UInt8(1) << ($0 % 8)) == 0 }
        let dataCount = (file.contents.count + 511) / 512
        guard free.count >= dataCount + 1, let hint = free.first else {
            throw LisaError.unsupported("not enough free Lisa filesystem pages")
        }
        let freeSet = Set(free.dropFirst())
        let dataStart: Int
        if dataCount == 0 {
            dataStart = 0
        } else {
            guard let start = free.dropFirst().first(where: { start in
                start + dataCount <= bitmapSize &&
                    (start..<(start + dataCount)).allSatisfy { freeSet.contains($0) }
            }) else {
                throw LisaError.unsupported("Lisa file requires a contiguous free extent")
            }
            dataStart = start
        }
        let allocated = [hint] + (dataCount == 0 ? [] : Array(dataStart..<(dataStart + dataCount)))
        let freeCount = try disk.u32(mddf + 186)
        let fileCount = try disk.u16(mddf + 176)
        guard freeCount >= allocated.count, fileCount < UInt16.max else {
            throw LisaError.invalid("invalid Lisa filesystem allocation counters")
        }

        var newHint = file.hint
        newHint.replaceSubrange(0..<34, with: Data(repeating: 0, count: 34))
        newHint[0] = UInt8(encoded.count)
        newHint.replaceSubrange(1..<(1 + encoded.count), with: encoded)
        let timestamp = Date().timeIntervalSince1970 + 2_177_452_800
        guard timestamp >= 0, timestamp <= Double(UInt32.max) else {
            throw LisaError.unsupported("current date is outside the Lisa timestamp range")
        }
        newHint.put32(UInt32(timestamp), at: 34)
        newHint.put32(UInt32.random(in: 0...UInt32.max), at: 38)
        newHint.replaceSubrange(mapOffset..<(mapOffset + 68), with: Data(repeating: 0, count: 68))
        newHint.put32(UInt32(dataCount), at: mapOffset)
        newHint.put16(9, at: mapOffset + 4)
        newHint.put16(dataCount == 0 ? 0 : 1, at: mapOffset + 6)
        if dataCount > 0 {
            newHint.put32(UInt32(dataStart), at: mapOffset + 8)
            newHint.put16(UInt16(dataCount), at: mapOffset + 12)
        }
        var newRecord = file.catalogRecord
        newRecord.replaceSubrange(0..<36, with: Data(repeating: 0, count: 36))
        newRecord[0] = 36
        newRecord.replaceSubrange(3..<(3 + encoded.count), with: encoded)
        newRecord.put16(UInt16(first), at: 38)
        var node = catalog.data
        if catalog.flatSlots != nil {
            let index = flatHash(Array(encoded), count: maxFiles)
            let offset = index * 54
            guard node[offset + 34] == 0 || node[offset + 34] == 7 else {
                throw LisaError.unsupported("Lisa OS 2 catalog hash collision")
            }
            node.replaceSubrange(offset..<(offset + 54), with: Data(repeating: 0, count: 54))
            node[offset] = UInt8(encoded.count)
            node.replaceSubrange((offset + 1)..<(offset + 1 + encoded.count), with: encoded)
            node[offset + 34] = 3
            node.put16(UInt16(first), at: offset + 36)
        } else {
            var records = catalog.records
            let insertion = keys.firstIndex(where: { targetKey.lexicographicallyPrecedes($0) }) ?? keys.count
            records.insert(newRecord, at: insertion)
            let used = records.reduce(0) { $0 + $1.count }
            guard used <= 2034 - records.count * 2 else {
                throw LisaError.unsupported("Lisa filesystem catalog page is full")
            }
            node.replaceSubrange(0..<2036, with: Data(repeating: 0, count: 2036))
            var position = 0
            for (index, record) in records.enumerated() {
                node.replaceSubrange(position..<(position + record.count), with: record)
                node.put16(UInt16(position), at: 2034 - index * 2)
                position += record.count
            }
            node.put16(UInt16(position), at: 2034 - records.count * 2)
            node.put16(UInt16(records.count), at: 2036)
        }

        var sectors = image.sectors
        var tags = image.tags
        for (index, page) in catalog.pages.enumerated() {
            let offset = (base + page) * 512
            sectors.replaceSubrange(offset..<(offset + 512), with: node[(index * 512)..<((index + 1) * 512)])
        }
        for page in allocated { sectors[bitmap + page / 8] |= UInt8(1) << (page % 8) }
        let hintOffset = (base + hint) * 512
        sectors.replaceSubrange(hintOffset..<(hintOffset + 512), with: newHint)
        let hintTag = (base + hint) * 12
        tags.replaceSubrange(hintTag..<(hintTag + 12), with: Data([0, 1, 1, 0, 0, 0, 0, 0, 7, 255, 7, 255]))
        tags.put16(UInt16(bitPattern: -Int16(first)), at: hintTag + 4)
        for index in 0..<dataCount {
            let page = dataStart + index
            let offset = (base + page) * 512
            let start = index * 512
            let length = min(512, file.contents.count - start)
            sectors.replaceSubrange(offset..<(offset + 512), with: Data(repeating: 0, count: 512))
            sectors.replaceSubrange(offset..<(offset + length), with: file.contents[start..<(start + length)])
            let tag = (base + page) * 12
            tags.replaceSubrange(tag..<(tag + 12), with: Data(repeating: 0, count: 12))
            tags.put16(UInt16(first), at: tag + 4)
            tags.put16(UInt16(index), at: tag + 6)
            let next = index + 1 == dataCount ? 0x7ff : page + 1
            let previous = index == 0 ? 0x7ff : page - 1
            tags.put16(UInt16((length >> 5) << 11 | next), at: tag + 8)
            tags.put16(UInt16((length & 31) << 11 | previous), at: tag + 10)
        }
        sectors.put32(UInt32(hint), at: slot(first))
        sectors.put32(UInt32(dataStart), at: slot(first) + 4)
        sectors.put32(UInt32(file.contents.count), at: slot(first) + 8)
        var next = first + 1
        while next < maxFiles, try disk.u32(slot(next)) != 0 { next += 1 }
        sectors.put16(UInt16(next), at: mddf + 158)
        sectors.put16(fileCount + 1, at: mddf + 176)
        sectors.put32(freeCount - UInt32(allocated.count), at: mddf + 186)
        let result = try image.replacingTaggedSectors(with: sectors, tags: tags)
        let updated = try LisaVolume(data: result)
        guard let added = updated.entries.first(where: { $0.name == name }),
              try updated.data(for: added) == file.contents else {
            throw LisaError.invalid("added Lisa file did not verify")
        }
        return result
    }

    static func deletingFile(named name: String, from data: Data) throws -> Data {
        let image = try DiskImage(data: data)
        let volume = try LisaVolume(data: data)
        guard [2, 3].contains(volume.version), image.sectors.count == 409_600 else {
            throw LisaError.unsupported("filesystem deletion requires a Lisa OS 2 or 3 400K image")
        }
        let disk = Binary(bytes: image.sectors)
        let tags = Binary(bytes: image.tags)
        let base = Int(try disk.u16(14))
        let mddf = base * 512
        let catalog = try catalogNode(in: image)
        try validateFlatAllocation(image, volume: volume, catalog: catalog)
        let catalogPages = catalog.pages
        let node = catalog.data
        var records = catalog.records
        let targetName = Data(name.utf8)
        guard !targetName.isEmpty, targetName.count <= 32,
              targetName.allSatisfy({ (0x20...0x7e).contains($0) }) else {
            throw LisaError.unsupported("unsupported Lisa filesystem file name")
        }
        var found: Int?
        for (index, record) in records.enumerated() {
            let r = Binary(bytes: record)
            guard record.count >= 40 else { throw LisaError.invalid("short Lisa filesystem catalog record") }
            if try r.u8(36) == 3, try r.u16(1) == 0 {
                let bytes = try r.data(3, 33)
                guard let end = bytes.firstIndex(of: 0) else {
                    throw LisaError.invalid("unterminated Lisa filesystem file name")
                }
                if Data(bytes.prefix(end)) == targetName {
                    guard found == nil, record.count == 64 else {
                        throw LisaError.invalid("ambiguous Lisa filesystem file")
                    }
                    found = index
                }
            }
        }
        guard let index = found else { throw LisaError.invalid("Lisa filesystem file not found") }
        let fileRecord = Binary(bytes: records[index])
        let id = Int(try fileRecord.u16(38))
        guard id >= 5, id <= Int(Int16.max),
              records.enumerated().allSatisfy({ item in
                  item.offset == index || (try? Binary(bytes: item.element).u8(36)) != 3 ||
                      (try? Binary(bytes: item.element).u16(38)) != UInt16(id)
              }) else {
            throw LisaError.invalid("Lisa filesystem file ID is reserved or shared")
        }
        guard let entry = volume.entries.first(where: { $0.fileID == id && $0.name == name }) else {
            throw LisaError.invalid("Lisa filesystem file does not match the catalog")
        }
        _ = try volume.data(for: entry)

        let packing = Int(try disk.u16(mddf + 152))
        let maxFiles = Int(try disk.u16(mddf + 160))
        let sList = Int(try disk.u32(mddf + 148))
        let bitmapStart = Int(try disk.u32(mddf + 136))
        let bitmapSize = Int(try disk.u32(mddf + 140))
        let bitmapPages = Int(try disk.u16(mddf + 146))
        let mapOffset = Int(try disk.u16(mddf + 276))
        guard id < maxFiles, packing > 0, bitmapPages > 0, bitmapSize <= bitmapPages * 4096,
              bitmapStart > 0, bitmapStart + bitmapPages <= 800 - base,
              try disk.u16(mddf + 162) == 1, try disk.u16(mddf + 278) == 0 else {
            throw LisaError.unsupported("unsupported Lisa filesystem allocation layout")
        }
        let slot = (base + sList + id / packing) * 512 + (id % packing) * 14
        let hint = Int(try disk.u32(slot))
        let first = Int(try disk.u32(slot + 4))
        let size = Int(try disk.u32(slot + 8))
        guard hint > 0, hint < bitmapSize, base + hint < 800, size == entry.size,
              try tags.u16((base + hint) * 12 + 4) == UInt16(bitPattern: -Int16(id)),
              try tags.u16((base + hint) * 12 + 6) == 0 else {
            throw LisaError.invalid("invalid Lisa file allocation header")
        }
        let leader = Binary(bytes: try disk.data((base + hint) * 512, 512))
        let extents = Int(try leader.u16(mapOffset + 6))
        let maxExtents = Int(try leader.u16(mapOffset + 4))
        guard extents <= maxExtents, extents <= 10, mapOffset + 8 + extents * 6 <= 512,
              try leader.u8(44) == 14, try leader.u8(72) == 0,
              try leader.u8(76) == 0 else {
            throw LisaError.unsupported("unsupported or protected Lisa file")
        }
        guard try leader.u8(0) == targetName.count,
              try leader.data(1, targetName.count) == targetName,
              try fileRecord.u32(48) == UInt32(size) else {
            throw LisaError.invalid("Lisa file header or catalog size does not match the file")
        }
        var pages: [Int] = []
        for extent in 0..<extents {
            let start = Int(try leader.u32(mapOffset + 8 + extent * 6))
            let length = Int(try leader.u16(mapOffset + 12 + extent * 6))
            guard length > 0, start > 0, start < bitmapSize, length <= bitmapSize - start,
                  base + start + length <= 800 else {
                throw LisaError.invalid("invalid Lisa file extent")
            }
            pages.append(contentsOf: start..<(start + length))
        }
        guard pages.count == Int(try leader.u32(mapOffset)),
              pages.count == (size + 511) / 512,
              (pages.first ?? 0) == first,
              Set(pages + [hint]).count == pages.count + 1 else {
            throw LisaError.unsupported("Lisa file allocation does not match its logical size")
        }
        let bitmap = (base + bitmapStart) * 512
        for page in pages + [hint] {
            guard page < bitmapSize, image.sectors[bitmap + page / 8] & (1 << (page % 8)) != 0,
                  !catalogPages.contains(page),
                  try tags.u16((base + page) * 12 + 4) ==
                    (page == hint ? UInt16(bitPattern: -Int16(id)) : UInt16(id)) else {
                throw LisaError.invalid("Lisa file has inconsistent allocated pages")
            }
        }
        let freeCount = try disk.u32(mddf + 186)
        let fileCount = try disk.u16(mddf + 176)
        guard freeCount <= UInt32.max - UInt32(pages.count + 1), fileCount > 0 else {
            throw LisaError.invalid("invalid Lisa filesystem counters")
        }
        var newNode = node
        if let slots = catalog.flatSlots {
            let offset = slots[index] * 54
            newNode.replaceSubrange(offset..<(offset + 54), with: Data(repeating: 0, count: 54))
            newNode[offset + 34] = 7
        } else {
            records.remove(at: index)
            newNode.replaceSubrange(0..<2036, with: Data(repeating: 0, count: 2036))
            var offset = 0
            for (i, record) in records.enumerated() {
                newNode.replaceSubrange(offset..<(offset + record.count), with: record)
                newNode.put16(UInt16(offset), at: 2034 - i * 2)
                offset += record.count
            }
            newNode.put16(UInt16(offset), at: 2034 - records.count * 2)
            newNode.put16(UInt16(records.count), at: 2036)
        }
        var sectors = image.sectors
        var newTags = image.tags
        for (index, page) in catalogPages.enumerated() {
            let start = (base + page) * 512
            sectors.replaceSubrange(start..<(start + 512),
                                    with: newNode[(index * 512)..<((index + 1) * 512)])
        }
        for page in pages + [hint] {
            sectors[bitmap + page / 8] &= ~(UInt8(1) << (page % 8))
        }
        newTags.put16(0, at: (base + hint) * 12 + 4)
        sectors.replaceSubrange(slot..<(slot + 12), with: Data(repeating: 0, count: 12))
        sectors.put16(try disk.u16(slot + 12) &+ 1, at: slot + 12)
        let firstEmpty = try disk.u16(mddf + 158)
        sectors.put16(min(firstEmpty, UInt16(id)), at: mddf + 158)
        sectors.put16(fileCount - 1, at: mddf + 176)
        sectors.put32(freeCount + UInt32(pages.count + 1), at: mddf + 186)
        let result = try image.replacingTaggedSectors(with: sectors, tags: newTags)
        _ = try LisaVolume(data: result)
        return result
    }
}
