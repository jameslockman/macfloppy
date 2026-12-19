import Foundation

public enum LisaBlankImageVersion: Int, Sendable {
    case os2 = 2
    case os3 = 3
}

public enum LisaBlankImage {
    private struct SystemFile {
        let id: Int
        let name: String
        let data: Data
        let leaderBlock: Int
        let firstDataBlock: Int
    }

    private struct CatalogEntry {
        let name: String
        let fileID: Int
    }

    public static func make(version: LisaBlankImageVersion, name: String) throws -> Data {
        guard let nameData = name.data(using: .macOSRoman),
              !nameData.isEmpty, nameData.count <= 32, !nameData.contains(0) else {
            throw LisaError.invalid("Lisa volume name must be 1 to 32 Mac Roman bytes")
        }

        let baseBlock = version == .os2 ? 28 : 80
        let treeRoot = 20
        let desktopCatalog = try makeDesktopCatalog()
        let files = version == .os2
            ? [
                SystemFile(id: 5, name: "{!CATALOG}$R", data: Data(repeating: 0, count: 512),
                           leaderBlock: 4, firstDataBlock: 5),
                SystemFile(id: 6, name: "{!CATALOG}", data: desktopCatalog,
                           leaderBlock: 6, firstDataBlock: 7),
                SystemFile(id: 7, name: "{!SaveDesktop}", data: Data(repeating: 0, count: 14),
                           leaderBlock: 12, firstDataBlock: 13)
            ]
            : [
                SystemFile(id: 5, name: "{!CATALOG}", data: desktopCatalog,
                           leaderBlock: 4, firstDataBlock: 5),
                SystemFile(id: 6, name: "{!CATALOG}$R", data: Data(repeating: 0, count: 512),
                           leaderBlock: 10, firstDataBlock: 11),
                SystemFile(id: 7, name: "{!SaveDesktop}", data: Data(repeating: 0, count: 14),
                           leaderBlock: 12, firstDataBlock: 13)
            ]
        let directory = files.map { CatalogEntry(name: $0.name, fileID: $0.id) }
        let directoryData = try makeLisaDirectory(directory, version: version)

        var sectors = Data(repeating: 0, count: 409_600)
        var tags = Data(repeating: 0, count: 9_600)
        sectors.put16(0xaaaa, at: 4)
        sectors.put16(UInt16(baseBlock), at: 14)

        let header = baseBlock * 512
        sectors.put16(version == .os2 ? 15 : 17, at: header)
        sectors[header + 12] = UInt8(nameData.count)
        sectors.replaceSubrange((header + 13)..<(header + 13 + nameData.count), with: nameData)
        sectors.put16(512, at: header + 126)
        sectors.put32(1, at: header + 148)
        sectors.put16(16, at: header + 152)
        sectors.put16(1, at: header + 154)
        sectors.put16(8, at: header + 160)
        sectors.put16(128, at: header + 276)
        if version == .os3 {
            sectors.put32(UInt32(treeRoot), at: header + 302)
            sectors.put16(1, at: header + 306)
        }

        for block in 0..<27 {
            writeTag(&tags, block: block, fileID: block == 0 ? 0xaaaa : 0xbbbb,
                     index: UInt16(block), previous: 0x7ff, next: 0x87ff)
        }
        let sfileTable = (baseBlock + 1) * 512
        try writeFile(id: 4, size: directoryData.count, leaderBlock: 2, firstDataBlock: 3,
                      data: directoryData, baseBlock: baseBlock, sfileTable: sfileTable,
                      sectors: &sectors, tags: &tags)
        for file in files {
            try writeFile(id: file.id, size: file.data.count, leaderBlock: file.leaderBlock,
                          firstDataBlock: file.firstDataBlock, data: file.data, baseBlock: baseBlock,
                          sfileTable: sfileTable, sectors: &sectors, tags: &tags)
        }
        if version == .os3 {
            try writeTreeCatalog(directory, root: treeRoot, baseBlock: baseBlock,
                                 sectors: &sectors, tags: &tags)
        }

        return makeDiskCopy42(sectors: sectors, tags: tags, name: "MacFloppy Lisa OS \(version.rawValue)")
    }

    private static func makeLisaDirectory(_ entries: [CatalogEntry], version: LisaBlankImageVersion) throws -> Data {
        if version == .os2 {
            var data = Data(repeating: 0, count: entries.count * 54)
            for (index, entry) in entries.enumerated() {
                guard let name = entry.name.data(using: .macOSRoman), name.count <= 32 else {
                    throw LisaError.invalid("Lisa system filename is too long")
                }
                let offset = index * 54
                data[offset] = UInt8(name.count)
                data.replaceSubrange((offset + 1)..<(offset + 1 + name.count), with: name)
                data[offset + 34] = 3
                data.put16(UInt16(entry.fileID), at: offset + 36)
            }
            return data
        }

        var data = Data(repeating: 0, count: 40 * entries.count)
        for (index, entry) in entries.enumerated() {
            guard let name = entry.name.data(using: .macOSRoman), name.count <= 32 else {
                throw LisaError.invalid("Lisa system filename is too long")
            }
            let offset = index * 40
            data.put16(0, at: offset + 1)
            data.replaceSubrange((offset + 3)..<(offset + 3 + name.count), with: name)
            data[offset + 3 + name.count] = 0
            data[offset + 36] = 3
            data.put16(UInt16(entry.fileID), at: offset + 38)
        }
        return data
    }

    private static func makeDesktopCatalog() throws -> Data {
        let objects: [(parent: UInt32, id: UInt32, kind: UInt16, name: String)] = [
            (0, 3, 17, "Clipboard"),
            (0, 1, 25, "Diskette"),
            (0, 2, 6, "Wastebasket"),
            (1, 7, 16, "Empty Folders")
        ]
        let pageSize = 2048
        let root = 512
        let descriptor = pageSize - 12
        var data = Data(repeating: 0, count: root + pageSize)
        data.put16(0x9999, at: 0)
        data[2] = 1
        data.put32(UInt32(root), at: 8)
        data.put32(UInt32(objects.count), at: 16)
        data.put16(UInt16(pageSize), at: 20)
        data.put16(1, at: 32)
        data.put32(UInt32(root), at: 34)
        data.put16(0x9797, at: 0x42)

        var nextOffset = 0
        for (index, object) in objects.enumerated() {
            guard let name = object.name.data(using: .macOSRoman) else {
                throw LisaError.invalid("Lisa Desktop object name is not Mac Roman")
            }
            let recordSize = 56 + name.count
            let recordOffset = root + nextOffset
            data.put32(object.parent, at: recordOffset)
            data.put16(UInt16(name.count), at: recordOffset + 4)
            data.put16(56, at: recordOffset + 6)
            data.put32(object.id, at: recordOffset + 8)
            data.put16(object.kind, at: recordOffset + 12)
            data.replaceSubrange((recordOffset + 56)..<(recordOffset + 56 + name.count), with: name)
            data.put16(UInt16(nextOffset), at: root + descriptor - 2 - index * 2)
            nextOffset += recordSize
        }
        data.put16(UInt16(nextOffset), at: root + descriptor - 2 - objects.count * 2)
        data.put16(UInt16(objects.count), at: root + descriptor)
        data.put16(0x9999, at: root + descriptor + 2)
        data.put32(UInt32.max, at: root + descriptor + 4)
        data.put32(UInt32.max, at: root + descriptor + 8)
        return data
    }

    private static func writeFile(
        id: Int,
        size: Int,
        leaderBlock: Int,
        firstDataBlock: Int,
        data: Data,
        baseBlock: Int,
        sfileTable: Int,
        sectors: inout Data,
        tags: inout Data
    ) throws {
        let pageCount = (data.count + 511) / 512
        guard pageCount > 0, firstDataBlock + pageCount <= 800 - baseBlock else {
            throw LisaError.invalid("Lisa blank image file allocation exceeds the disk")
        }
        let sfile = sfileTable + id * 14
        sectors.put32(UInt32(leaderBlock), at: sfile)
        sectors.put32(UInt32(size), at: sfile + 8)

        let leader = (baseBlock + leaderBlock) * 512 + 128
        sectors.put32(UInt32(pageCount), at: leader)
        sectors.put16(9, at: leader + 4)
        sectors.put16(1, at: leader + 6)
        sectors.put32(UInt32(firstDataBlock), at: leader + 8)
        sectors.put16(UInt16(pageCount), at: leader + 12)
        writeTag(&tags, block: baseBlock + leaderBlock,
                 fileID: UInt16(truncatingIfNeeded: 0x1_0000 - id),
                 index: 0, previous: 0x7ff, next: 0x7ff)

        for page in 0..<pageCount {
            let block = firstDataBlock + page
            let start = page * 512
            let end = min(start + 512, data.count)
            let destination = (baseBlock + block) * 512
            sectors.replaceSubrange(destination..<(destination + end - start), with: data[start..<end])
            writeTag(&tags, block: baseBlock + block, fileID: UInt16(id), index: UInt16(page),
                     previous: page == 0 ? 0x7ff : UInt16(block - 1),
                     next: page + 1 == pageCount ? 0x7ff : UInt16(block + 1))
        }
    }

    private static func writeTreeCatalog(
        _ entries: [CatalogEntry],
        root: Int,
        baseBlock: Int,
        sectors: inout Data,
        tags: inout Data
    ) throws {
        guard entries.count <= 512, root + 4 <= 800 - baseBlock else {
            throw LisaError.invalid("Lisa OS 3 catalog exceeds the blank image")
        }
        var pages = Data(repeating: 0, count: 2048)
        let descriptor = 2036
        var nextOffset = 0
        for (index, entry) in entries.enumerated() {
            guard let name = entry.name.data(using: .macOSRoman), name.count <= 32 else {
                throw LisaError.invalid("Lisa system filename is too long")
            }
            let offset = index * 40
            pages.put16(0, at: offset + 1)
            pages.replaceSubrange((offset + 3)..<(offset + 3 + name.count), with: name)
            pages[offset + 3 + name.count] = 0
            pages[offset + 36] = 3
            pages.put16(UInt16(entry.fileID), at: offset + 38)
            pages.put16(UInt16(nextOffset), at: descriptor - 2 - index * 2)
            nextOffset += 40
        }
        pages.put16(UInt16(nextOffset), at: descriptor - 2 - entries.count * 2)
        pages.put16(UInt16(entries.count), at: descriptor)
        pages[2046] = 0
        pages.put32(UInt32.max, at: 2042)

        for index in 0..<4 {
            let block = root + index
            let physical = (baseBlock + block) * 512
            sectors.replaceSubrange(physical..<(physical + 512),
                                     with: pages[(index * 512)..<((index + 1) * 512)])
            writeTag(&tags, block: baseBlock + block, fileID: 4, index: UInt16(index),
                     previous: index == 0 ? 0x7ff : UInt16(block - 1),
                     next: UInt16(block + 1))
        }
    }

    private static func writeTag(
        _ tags: inout Data,
        block: Int,
        fileID: UInt16,
        index: UInt16,
        previous: UInt16,
        next: UInt16
    ) {
        let offset = block * 12
        tags.put16(fileID, at: offset + 4)
        tags.put16(index, at: offset + 6)
        tags.put16(next, at: offset + 8)
        tags.put16(previous, at: offset + 10)
    }

    private static func makeDiskCopy42(sectors: Data, tags: Data, name: String) -> Data {
        var header = Data(repeating: 0, count: 84)
        if let name = name.data(using: .macOSRoman), name.count <= 63 {
            header[0] = UInt8(name.count)
            header.replaceSubrange(1..<(1 + name.count), with: name)
        }
        header.put32(UInt32(sectors.count), at: 64)
        header.put32(UInt32(tags.count), at: 68)
        header.put32(DiskImage.checksum(sectors), at: 72)
        header.put32(DiskImage.checksum(Data(tags.dropFirst(12))), at: 76)
        header[80] = 0
        header[81] = 0x02
        header.put16(0x0100, at: 82)
        return header + sectors + tags
    }
}
