import XCTest
@testable import HFSCore
import FloppyIO

final class LisaVolumeTests: XCTestCase {
    private func twiggyImage() -> Data {
        let blocks = 1702
        let base = 41
        var sectors = Data(repeating: 0, count: blocks * 512)
        var tags = Data(repeating: 0, count: blocks * 12)
        let header = base * 512
        sectors.put16(14, at: header)
        sectors.putName("Twiggy", at: header + 12)
        sectors.put16(512, at: header + 126)
        sectors.put32(2, at: header + 148)
        sectors.put16(16, at: header + 152)
        sectors.put16(1, at: header + 154)
        sectors.put16(8, at: header + 160)
        sectors.put16(1, at: header + 172)
        func label(_ physical: Int, _ file: UInt16, _ index: UInt16, _ previous: UInt16, _ next: UInt16) {
            let offset = physical * 12
            tags.put16(file, at: offset + 4)
            tags.put16(index, at: offset + 6)
            tags.put16(next, at: offset + 8)
            tags.put16(previous, at: offset + 10)
        }
        func map(_ physical: Int, _ extents: [(UInt32, UInt16)]) {
            let offset = physical * 512
            sectors.put32(UInt32(extents.reduce(0) { $0 + Int($1.1) }), at: offset)
            sectors.put16(83, at: offset + 4)
            sectors.put16(UInt16(extents.count), at: offset + 6)
            for (index, extent) in extents.enumerated() {
                sectors.put32(extent.0, at: offset + 8 + index * 6)
                sectors.put16(extent.1, at: offset + 12 + index * 6)
            }
        }
        label(base, 1, 0, 0x7ff, 0x7ff)
        label(43, 3, 0, 0x7ff, 0x7ff)
        let table = 43 * 512
        sectors.put32(7, at: table + 4 * 14)
        sectors.put32(108, at: table + 4 * 14 + 8)
        sectors.put32(10, at: table + 5 * 14)
        sectors.put32(513, at: table + 5 * 14 + 8)
        label(48, 0xfffc, 0, 0x7ff, 8)
        label(49, 0xfffc, 1, 7, 0x7ff)
        map(49, [(9, 1)])
        label(50, 4, 0, 0x7ff, 0x7ff)
        sectors.putName("File", at: 50 * 512)
        sectors[50 * 512 + 34] = 3
        sectors.put16(5, at: 50 * 512 + 36)
        sectors.putName("Pipe", at: 50 * 512 + 54)
        sectors[50 * 512 + 54 + 34] = 4
        label(51, 0xfffb, 0, 0x7ff, 11)
        label(1500, 0xfffb, 1, 10, 0x7ff)
        map(1500, [(15, 1), (30, 1), (40, 1)])
        label(1600, 5, 0, 0x7ff, 30)
        label(70, 5, 1, 15, 0x7ff)
        sectors[1600 * 512] = 0x41
        sectors[70 * 512] = 0x42
        var image = Fixture.diskCopyImage(sectors: sectors, withTags: true)
        image[80] = 0x54
        image[81] = 1
        image.replaceSubrange((84 + sectors.count)..<image.count, with: tags)
        image.put32(Fixture.diskCopyChecksum(Data(tags.dropFirst(12))), at: 76)
        image.append(Data(repeating: 0x1a, count: 996))
        return image
    }

    func testTwiggyFragmentedFileAndUnusedAllocation() throws {
        let image = twiggyImage()
        XCTAssertTrue(LisaVolume.recognizes(image))
        let volume = try LisaVolume(data: image)
        XCTAssertEqual(volume.version, 1)
        XCTAssertEqual(volume.entries.map(\.name), ["File"])
        XCTAssertEqual(volume.warnings.count, 1)
        let contents = try volume.data(for: volume.entries[0])
        XCTAssertEqual(contents.count, 513)
        XCTAssertEqual(contents.first, 0x41)
        XCTAssertEqual(contents.last, 0x42)
    }

    func testTaggedSectorReplacementPreservesPaddingAndUpdatesBothChecksums() throws {
        let original = twiggyImage()
        let image = try DiskImage(data: original)
        var sectors = image.sectors
        var tags = image.tags
        sectors[100] ^= 0x80
        tags[100] ^= 0x40
        let replacement = try image.replacingTaggedSectors(with: sectors, tags: tags)
        let parsed = try DiskImage(data: replacement)
        XCTAssertEqual(parsed.sectors, sectors)
        XCTAssertEqual(parsed.tags, tags)
        XCTAssertEqual(replacement.suffix(996), original.suffix(996))
        XCTAssertEqual(original, twiggyImage())
        XCTAssertThrowsError(try image.replacingSectors(with: sectors))
        XCTAssertThrowsError(try image.replacingTaggedSectors(with: sectors.dropLast(), tags: tags))
        XCTAssertThrowsError(try image.replacingTaggedSectors(with: sectors, tags: tags.dropLast()))

        let raw = try DiskImage(data: Data(repeating: 0, count: 2048))
        XCTAssertThrowsError(try raw.replacingTaggedSectors(with: raw.sectors, tags: Data()))
    }

    func testTwiggyRejectsCorruptOrAmbiguousLabelsAndPadding() throws {
        let image = twiggyImage()
        let tagStart = 84 + 1702 * 512
        var missing = image
        missing.put16(0, at: tagStart + 70 * 12 + 4)
        missing.put32(Fixture.diskCopyChecksum(missing.subdata(in: (tagStart + 12)..<(tagStart + 1702 * 12))), at: 76)
        let missingVolume = try LisaVolume(data: missing)
        XCTAssertThrowsError(try missingVolume.data(for: missingVolume.entries[0]))

        var ambiguous = image
        let original = (tagStart + 70 * 12)..<(tagStart + 71 * 12)
        ambiguous.replaceSubrange((tagStart + 71 * 12)..<(tagStart + 72 * 12),
                                  with: image.subdata(in: original))
        ambiguous.put32(Fixture.diskCopyChecksum(ambiguous.subdata(in: (tagStart + 12)..<(tagStart + 1702 * 12))), at: 76)
        let ambiguousVolume = try LisaVolume(data: ambiguous)
        XCTAssertThrowsError(try ambiguousVolume.data(for: ambiguousVolume.entries[0]))

        var badPadding = image
        badPadding[badPadding.count - 1] = 0
        XCTAssertThrowsError(try DiskImageInspection(data: badPadding))
        var badChecksum = image
        badChecksum[84 + 100] ^= 1
        XCTAssertThrowsError(try DiskImageInspection(data: badChecksum))
    }

    private func image(collision: Bool = false, corruptTag: Bool = false, badExtent: Bool = false) -> Data {
        var sectors = Data(repeating: 0, count: 409_600)
        var tags = Data(repeating: 0, count: 9_600)
        let base = 28
        let mddf = base * 512
        sectors.put16(0xaaaa, at: 4)
        sectors.put16(UInt16(base), at: 14)
        sectors.put16(15, at: mddf)
        sectors.putName("Lisa Test", at: mddf + 12)
        sectors.put16(512, at: mddf + 126)
        sectors.put32(1, at: mddf + 148)
        sectors.put16(16, at: mddf + 152)
        sectors.put16(1, at: mddf + 154)
        sectors.put16(8, at: mddf + 160)
        sectors.put16(128, at: mddf + 276)
        let slist = (base + 1) * 512
        func sfile(_ id: Int, hint: UInt32, size: UInt32) {
            sectors.put32(hint, at: slist + id * 14)
            sectors.put32(size, at: slist + id * 14 + 8)
        }
        func map(_ hint: Int, _ extents: [(UInt32, UInt16)]) {
            let offset = (base + hint) * 512 + 128
            sectors.put32(UInt32(extents.reduce(0) { $0 + Int($1.1) }), at: offset)
            sectors.put16(9, at: offset + 4)
            sectors.put16(UInt16(extents.count), at: offset + 6)
            for (index, extent) in extents.enumerated() {
                sectors.put32(extent.0, at: offset + 8 + index * 6)
                sectors.put16(extent.1, at: offset + 12 + index * 6)
            }
        }
        func label(_ block: Int, _ file: UInt16, _ index: UInt16, _ previous: UInt16, _ next: UInt16) {
            let offset = (base + block) * 12
            tags.put16(file, at: offset + 4)
            tags.put16(index, at: offset + 6)
            tags.put16(next, at: offset + 8)
            tags.put16(previous, at: offset + 10)
        }
        sfile(4, hint: 2, size: 432)
        map(2, [(3, 1)])
        label(3, 4, 0, 0x7ff, 0x7ff)
        let catalog = (base + 3) * 512
        sectors.putName("A/B", at: catalog)
        sectors[catalog + 34] = 3
        sectors.put16(5, at: catalog + 36)
        sectors.putName(collision ? "A:B" : "Empty", at: catalog + 54)
        sectors[catalog + 54 + 34] = 3
        sectors.put16(6, at: catalog + 54 + 36)
        sfile(5, hint: 4, size: 513)
        map(4, [(5, 1), (badExtent ? 800 : 7, 1)])
        label(4, 0xfffb, 0, 0x7ff, 0x7ff)
        label(5, corruptTag ? 6 : 5, 0, 0x7ff, 0x7ff)
        label(7, 5, 1, 5, 0x7ff)
        sectors[(base + 5) * 512] = 0x41
        sectors[(base + 7) * 512] = 0x42
        var image = Fixture.diskCopyImage(sectors: sectors, withTags: true)
        image.replaceSubrange((84 + sectors.count)..<image.count, with: tags)
        image.put32(Fixture.diskCopyChecksum(Data(tags.dropFirst(12))), at: 76)
        return image
    }

    func testOS2FragmentedFileAndEmptyFile() throws {
        let volume = try LisaVolume(data: image())
        XCTAssertEqual(volume.version, 2)
        XCTAssertEqual(volume.entries.map(\.name), ["A/B", "Empty"])
        let data = try volume.data(for: volume.entries[0])
        XCTAssertEqual(data.count, 513)
        XCTAssertEqual(data.first, 0x41)
        XCTAssertEqual(data.last, 0x42)
        XCTAssertEqual(try volume.data(for: volume.entries[1]), Data())
    }

    func testReplacingSameLengthFileIsStagedAndPreservesOtherData() throws {
        let original = image()
        let volume = try LisaVolume(data: original)
        let file = volume.entries[0]
        let replacement = Data(repeating: 0x58, count: file.size)
        let edited = try volume.replacingFileData(replacement, for: file)
        let updated = try LisaVolume(data: edited)
        XCTAssertEqual(try updated.data(for: updated.entries[0]), replacement)
        XCTAssertEqual(try volume.data(for: file).first, 0x41)
        XCTAssertEqual(try updated.data(for: updated.entries[1]), Data())
        XCTAssertEqual(try DiskImage(data: edited).tags, try DiskImage(data: original).tags)
        XCTAssertThrowsError(try volume.replacingFileData(replacement.dropLast(), for: file))
        XCTAssertThrowsError(try volume.replacingFileData(Data(), for: volume.entries[1]))
        let damaged = try LisaVolume(data: image(corruptTag: true))
        XCTAssertThrowsError(try damaged.replacingFileData(replacement, for: damaged.entries[0]))
    }

    func testRejectsCorruptLabelsAndOutOfBoundsExtents() throws {
        for data in [image(corruptTag: true), image(badExtent: true)] {
            let volume = try LisaVolume(data: data)
            XCTAssertThrowsError(try volume.data(for: volume.entries[0]))
        }
    }

    private func treeImage(cyclicPages: Bool = false, cyclicDirectory: Bool = false) -> Data {
        var image = image()
        let dataStart = 84
        let tagStart = dataStart + 409_600
        let base = 28
        let mddf = dataStart + base * 512
        image.put16(17, at: mddf)
        image.put32(10, at: mddf + 302)
        image.put16(2, at: mddf + 306)
        for start in [10, 14] {
            for index in 0..<4 {
                let tag = tagStart + (base + start + index) * 12
                image.put16(4, at: tag + 4)
                image.put16(UInt16(index), at: tag + 6)
                image.put16(UInt16(index == 3 ? 0x7ff : start + index + 1), at: tag + 8)
                image.put16(UInt16(index == 0 ? 0x7ff : start + index - 1), at: tag + 10)
            }
        }
        if cyclicPages { image.put16(10, at: tagStart + (base + 10) * 12 + 8) }
        let root = dataStart + (base + 10) * 512
        image.put32(14, at: root)
        image.put16(cyclicDirectory ? 77 : 0, at: root + 5)
        image.replaceSubrange((root + 7)..<(root + 10), with: Data("Dir".utf8))
        image[root + 4 + 36] = 1
        image.put16(77, at: root + 4 + 38)
        image.put16(1, at: root + 2036)
        image[root + 2046] = 1
        let leaf = dataStart + (base + 14) * 512
        image.put16(77, at: leaf + 1)
        image.replaceSubrange((leaf + 3)..<(leaf + 7), with: Data("File".utf8))
        image[leaf + 36] = 3
        image.put16(5, at: leaf + 38)
        image.put16(1, at: leaf + 2036)
        image.put32(Fixture.diskCopyChecksum(image.subdata(in: dataStart..<tagStart)), at: 72)
        image.put32(Fixture.diskCopyChecksum(image.subdata(in: (tagStart + 12)..<image.count)), at: 76)
        return image
    }

    func testOS3NestedDirectoryAndMultilevelTree() throws {
        let volume = try LisaVolume(data: treeImage())
        XCTAssertEqual(volume.entries.map(\.name), ["Dir", "File"])
        XCTAssertEqual(volume.entries[1].parentID, volume.entries[0].id)
        XCTAssertEqual(try volume.data(for: volume.entries[1]).count, 513)
        XCTAssertThrowsError(try LisaVolume(data: treeImage(cyclicPages: true)))
        XCTAssertThrowsError(try LisaVolume(data: treeImage(cyclicDirectory: true)))
    }

    func testExportRejectsConvertedNameCollisionWithoutLeavingOutput() throws {
        let volume = try LisaVolume(data: image(collision: true))
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        let output = parent.appendingPathComponent("output")
        XCTAssertThrowsError(try LisaExport.export(volume, to: output))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty)
    }

    func testExportPreservesBytesAndDoesNotReplaceDestination() throws {
        let volume = try LisaVolume(data: image())
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        let output = parent.appendingPathComponent("output")
        try LisaExport.export(volume, to: output)
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("A:B")),
                       try volume.data(for: volume.entries[0]))
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("Empty")), Data())
        XCTAssertThrowsError(try LisaExport.export(volume, to: output))
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("A:B")),
                       try volume.data(for: volume.entries[0]))
    }

    func testSelectiveExportSkipsUnselectedDamagedFilesAndValidatesSelection() throws {
        let volume = try LisaVolume(data: image(corruptTag: true))
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        let output = parent.appendingPathComponent("selection")
        try LisaExport.exportItems(volume, ids: [volume.entries[1].id], to: output)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), ["Empty"])
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("Empty")), Data())
        XCTAssertThrowsError(try LisaExport.exportItems(volume, ids: [], to: parent.appendingPathComponent("empty")))
        XCTAssertThrowsError(try LisaExport.exportItems(volume, ids: [999], to: parent.appendingPathComponent("invalid")))
        XCTAssertThrowsError(try LisaExport.exportItems(volume, ids: [volume.entries[0].id],
                                                        to: parent.appendingPathComponent("damaged")))
        XCTAssertThrowsError(try LisaExport.exportItems(volume, ids: [volume.entries[1].id], to: output))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), ["Empty"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: parent.appendingPathComponent("damaged").path))
    }

    func testSelectiveExportOfFolderAndNestedFile() throws {
        let volume = try LisaVolume(data: treeImage())
        let folder = volume.entries[0]
        let file = volume.entries[1]
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        let selectedFile = parent.appendingPathComponent("file")
        try LisaExport.exportItems(volume, ids: [file.id], to: selectedFile)
        XCTAssertEqual(try Data(contentsOf: selectedFile.appendingPathComponent("File")), try volume.data(for: file))
        let selectedFolder = parent.appendingPathComponent("folder")
        try LisaExport.exportItems(volume, ids: [folder.id, file.id], to: selectedFolder)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: selectedFolder.path), ["Dir"])
        XCTAssertEqual(try Data(contentsOf: selectedFolder.appendingPathComponent("Dir/File")), try volume.data(for: file))
    }

    func testExportItemWritesFileOrFolderWithoutOverwriting() throws {
        let volume = try LisaVolume(data: treeImage())
        let folder = volume.entries[0]
        let file = volume.entries[1]
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        let fileURL = parent.appendingPathComponent("File")
        try LisaExport.exportItem(volume, id: file.id, to: fileURL)
        XCTAssertEqual(try Data(contentsOf: fileURL), try volume.data(for: file))
        let folderURL = parent.appendingPathComponent("Dir")
        try LisaExport.exportItem(volume, id: folder.id, to: folderURL)
        XCTAssertEqual(try Data(contentsOf: folderURL.appendingPathComponent("File")), try volume.data(for: file))
        XCTAssertThrowsError(try LisaExport.exportItem(volume, id: file.id, to: fileURL))
        XCTAssertThrowsError(try LisaExport.exportItem(volume, id: folder.id, to: folderURL))
        XCTAssertThrowsError(try LisaExport.exportItem(volume, id: 999, to: parent.appendingPathComponent("missing")))
        XCTAssertEqual(try Data(contentsOf: fileURL), try volume.data(for: file))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: parent.path)), ["Dir", "File"])
        let flatVolume = try LisaVolume(data: image())
        XCTAssertEqual(LisaExport.nativeName(for: flatVolume.entries[0]), "A:B")
    }

    func testSelectiveExportOfMultipleFiles() throws {
        let volume = try LisaVolume(data: image())
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        let output = parent.appendingPathComponent("selection")
        try LisaExport.exportItems(volume, ids: Set(volume.entries.map(\.id)), to: output)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: output.path)), ["A:B", "Empty"])
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("A:B")), try volume.data(for: volume.entries[0]))
    }

    func testSelectiveExportOfProvidedLisaImageWhenEnabled() throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_SAMPLE to a tagged Lisa OS 2/3 sample.")
        }
        let imageURL = URL(fileURLWithPath: path)
        let original = try Data(contentsOf: imageURL)
        let volume = try LisaVolume(data: original)
        let file = try XCTUnwrap(volume.entries.first { !$0.isDirectory && !$0.name.contains("/") })
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        let output = parent.appendingPathComponent("selection")
        try LisaExport.exportItems(volume, ids: [file.id], to: output)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [file.name])
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent(file.name)), try volume.data(for: file))
        XCTAssertEqual(try Data(contentsOf: imageURL), original)
    }

    func testSelectiveExportRejectsConvertedNameCollisions() throws {
        let volume = try LisaVolume(data: image(collision: true))
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        let output = parent.appendingPathComponent("selection")
        XCTAssertThrowsError(try LisaExport.exportItems(volume, ids: Set(volume.entries.map(\.id)), to: output))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty)
    }
}
