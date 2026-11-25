import XCTest
import Darwin
@testable import HFSCore
import FloppyIO

final class ImageInsertionTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_700_000_000)

    func testAddBothForksMetadataAndDatesWithoutChangingExistingFiles() throws {
        let source = try sourceImage()
        let volume = try HFSVolume(data: source)
        let info = Data("APPLDEMO".utf8) + Data((0..<24).map(UInt8.init))
        let file = HFSFileToImport(name: "New App", dataFork: Data("EXEC".utf8),
                                   resourceFork: Data(repeating: 0x5a, count: 363_104), finderInfo: info,
                                   createdAt: date, modifiedAt: date)
        let result = try volume.addingFiles([file], modifiedAt: date)
        let copy = try HFSVolume(data: result)
        let imported = try copy.entry(id: 32)
        XCTAssertEqual(result.count, source.count)
        XCTAssertEqual(volume.sectorData, source)
        XCTAssertEqual(imported.name, "New App")
        XCTAssertEqual(imported.finderInfo, info)
        XCTAssertEqual(imported.createdAt, date)
        XCTAssertEqual(imported.modifiedAt, date)
        XCTAssertEqual(try copy.data(for: imported), file.dataFork)
        XCTAssertEqual(try copy.data(for: imported, fork: .resource), file.resourceFork)
        for original in volume.entries where !original.isDirectory {
            XCTAssertEqual(try copy.data(for: copy.entry(id: original.id)), try volume.data(for: original))
            XCTAssertEqual(try copy.data(for: copy.entry(id: original.id), fork: .resource),
                           try volume.data(for: original, fork: .resource))
        }
        XCTAssertEqual(try Binary(bytes: result).u32(1054), 33)
        XCTAssertEqual(try Binary(bytes: result).u16(1036), 2)
        XCTAssertEqual(try Binary(bytes: result).u32(1108), 3)
        XCTAssertEqual(result.subdata(in: 1024..<1536),
                       result.subdata(in: (result.count - 1024)..<(result.count - 512)))
        try copy.validateWriteAllocation()
    }

    func testCatalogGrowsThroughMultipleIndexLevelsInExistingFolder() throws {
        let volume = try HFSVolume(data: sourceImage())
        let files = (0..<300).reversed().map {
            HFSFileToImport(name: String(format: "Document %03d", $0), dataFork: Data(),
                            createdAt: date, modifiedAt: date)
        }
        let result = try volume.addingFiles(files, to: 17, modifiedAt: date)
        let copy = try HFSVolume(data: result)
        XCTAssertEqual(copy.entries.filter { $0.parentID == 17 }.count, 301)
        XCTAssertEqual(try Binary(bytes: result).u16(1036), 1)
        let tree = try catalog(copy)
        XCTAssertGreaterThanOrEqual(try Binary(bytes: tree).u16(14), 3)
        try HFSBTreeWriter.validate(tree, kind: .catalog)
        XCTAssertEqual(copy.entries.filter { $0.name.hasPrefix("Document ") }.count, 300)
    }

    func testFragmentedForkUsesOverflowRecords() throws {
        let volume = try HFSVolume(data: fragmentedImage())
        let bytes = Data((0..<(8 * 512)).map { UInt8($0 % 251) })
        let result = try volume.addingFiles([HFSFileToImport(name: "Fragmented", dataFork: bytes,
                                                           createdAt: date, modifiedAt: date)], modifiedAt: date)
        let copy = try HFSVolume(data: result)
        let file = try copy.entry(id: 32)
        XCTAssertEqual(file.dataExtents.count, 3)
        XCTAssertNotNil(copy.overflow[ExtentKey(id: 32, resource: false, start: 3)])
        XCTAssertEqual(try copy.data(for: file), bytes)
        try copy.validateWriteAllocation()
    }

    func testExactRemainingCapacityFitsAndOneMoreByteFails() throws {
        let volume = try HFSVolume(data: sourceImage())
        let capacity = volume.freeAllocationBlocks * volume.allocationBlockSize
        let bytes = Data(repeating: 0x39, count: capacity)
        let file = HFSFileToImport(name: "Full", dataFork: bytes, createdAt: date, modifiedAt: date)
        let copy = try HFSVolume(data: volume.addingFiles([file], modifiedAt: date))
        XCTAssertEqual(copy.freeAllocationBlocks, 0)
        XCTAssertEqual(try copy.data(for: copy.entry(id: 32)), bytes)
        XCTAssertThrowsError(try volume.addingFiles([
            HFSFileToImport(name: "Too Big", dataFork: bytes + Data([1]), createdAt: date, modifiedAt: date)
        ]))
    }

    func testCollisionInvalidNamesAndUnsupportedMetadataRefuseWholeBatch() throws {
        let source = try sourceImage()
        let volume = try HFSVolume(data: source)
        for name in ["read me", "Bad:Name", String(repeating: "a", count: 32), "Emoji\u{1f600}", "Bad\0Name"] {
            XCTAssertThrowsError(try volume.addingFiles([
                HFSFileToImport(name: "First", dataFork: Data([1])),
                HFSFileToImport(name: name, dataFork: Data([2]))
            ]), name)
        }
        XCTAssertThrowsError(try volume.addingFiles([
            HFSFileToImport(name: "Note One", dataFork: Data()),
            HFSFileToImport(name: "note\u{00a0}one", dataFork: Data())
        ]))
        XCTAssertThrowsError(try volume.addingFiles([
            HFSFileToImport(name: "Bad Metadata", dataFork: Data(), finderInfo: Data([0]))
        ]))
        XCTAssertThrowsError(try volume.addingFiles([
            HFSFileToImport(name: "Bad Date", dataFork: Data(), createdAt: Date(timeIntervalSince1970: .nan))
        ]))
        XCTAssertThrowsError(try volume.addingFiles([], to: 2))
        XCTAssertThrowsError(try volume.addingFiles([HFSFileToImport(name: "File", dataFork: Data())], to: 16))
        XCTAssertEqual(volume.sectorData, source)
    }

    func testDiskCopyChecksumsTagsAndWriteProtection() throws {
        let source = try sourceImage()
        let file = HFSFileToImport(name: "New", dataFork: Data([1]), createdAt: date, modifiedAt: date)
        let container = Fixture.diskCopyImage(sectors: source)
        let result = try HFSVolume(data: container).addingFiles([file], modifiedAt: date)
        let copy = try HFSVolume(data: result)
        XCTAssertEqual(copy.imageFormat, .diskCopy42)
        XCTAssertEqual(result.count, container.count)
        XCTAssertEqual(result.prefix(72), container.prefix(72))
        XCTAssertEqual(try copy.data(for: copy.entry(id: 32)), file.dataFork)
        XCTAssertThrowsError(try HFSVolume(data: Fixture.diskCopyImage(sectors: source, withTags: true)).addingFiles([file]))
        for attributes: UInt16 in [0, 0x0180, 0x8100] {
            var locked = source
            locked.put16(attributes, at: 1034)
            XCTAssertThrowsError(try HFSVolume(data: locked).addingFiles([file]))
        }
        let lockedCopy = try HFSVolume(data: HFSVolume(data: source).addingFiles([
            HFSFileToImport(name: "Locked", dataFork: Data([1]), createdAt: date, modifiedAt: date, locked: true)
        ]))
        XCTAssertThrowsError(try lockedCopy.replacingFork(id: 32, fork: .data, with: Data([2])))
    }

    func testBadIndexIsRejectedEvenThoughLeafReaderAcceptsIt() throws {
        var source = try sourceImage()
        let original = try HFSVolume(data: source)
        let tree = try catalog(original)
        let root = Int(try Binary(bytes: tree).u32(16))
        let base = root * 512
        let records = Int(try Binary(bytes: tree).u16(base + 10))
        let end = Int(try Binary(bytes: tree).u16(base + 510 - records * 2))
        var shifted = tree
        shifted.replaceSubrange((base + 16)..<(base + end + 2),
                                with: tree.subdata(in: (base + 14)..<(base + end)))
        for index in 0...records {
            let offset = base + 510 - index * 2
            shifted.put16(try Binary(bytes: tree).u16(offset) + 2, at: offset)
        }
        XCTAssertEqual(try BTree(data: shifted).records.map(\.bytes), try BTree(data: tree).records.map(\.bytes))
        XCTAssertThrowsError(try HFSBTreeWriter.validate(shifted, kind: .catalog))
        var corrupted = tree
        corrupted.put32(0, at: root * 512 + 14 + 38)
        store(corrupted, extents: original.catalogExtents, into: &source)
        let volume = try HFSVolume(data: source)
        XCTAssertThrowsError(try volume.addingFiles([HFSFileToImport(name: "No Write", dataFork: Data())]))
    }

    func testIncorrectDirectoryThreadIsRejectedBeforeInsertion() throws {
        var source = try sourceImage()
        let volume = try HFSVolume(data: source)
        var tree = try catalog(volume)
        for record in try BTree(data: tree).records {
            let reader = Binary(bytes: record.bytes)
            let body = (Int(try reader.u8(0)) + 2) & ~1
            if try reader.u8(body) == 3, try reader.u32(2) == 17 {
                tree.put32(1, at: record.offset + body + 10)
            }
        }
        store(tree, extents: volume.catalogExtents, into: &source)
        XCTAssertThrowsError(try HFSVolume(data: source).addingFiles([
            HFSFileToImport(name: "No Write", dataFork: Data())
        ]))
    }

    func testAllocationMapContinuationAndIndexCorruptionAreChecked() throws {
        let template = Fixture.header(nodes: 2, records: 0, last: 0)
        let rows = (0..<8000).map {
            Fixture.file(id: UInt32($0 + 16), parent: 2, name: String(format: "File %05d", $0),
                         bytes: 0, blocks: [5], resource: false)
        }
        let tree = try HFSBTreeWriter.build(rows, kind: .catalog, template: template, blockSize: 512)
        XCTAssertGreaterThan(try Binary(bytes: tree).u32(36), 2048)
        XCTAssertGreaterThan(try Binary(bytes: tree).u32(0), 0)
        try HFSBTreeWriter.validate(tree, kind: .catalog)
        var corrupted = tree
        corrupted[248] &= 0x7f
        XCTAssertThrowsError(try HFSBTreeWriter.validate(corrupted, kind: .catalog))
        var invalidMap = tree
        let map = Int(try Binary(bytes: tree).u32(0))
        invalidMap[map * 512 + 9] = 1
        XCTAssertThrowsError(try HFSBTreeWriter.validate(invalidMap, kind: .catalog))
    }

    func testFileThreadMustMatchItsOwnerAndCatalogFlag() throws {
        var source = try sourceImage()
        let volume = try HFSVolume(data: source)
        let template = try catalog(volume)
        var rows = try BTree(data: template).records.map(\.bytes)
        let fileIndex = try XCTUnwrap(rows.firstIndex {
            let reader = Binary(bytes: $0)
            let body = (Int(try reader.u8(0)) + 2) & ~1
            return try reader.u8(body) == 2 && reader.u32(body + 20) == 16
        })
        let body = (Int(rows[fileIndex][0]) + 2) & ~1
        rows[fileIndex][body + 2] |= 2
        let missingThread = try HFSBTreeWriter.build(rows, kind: .catalog, template: template, blockSize: 512)
        store(missingThread, extents: volume.catalogExtents, into: &source)
        let file = HFSFileToImport(name: "New", dataFork: Data(), createdAt: date, modifiedAt: date)
        XCTAssertThrowsError(try HFSVolume(data: source).addingFiles([file], modifiedAt: date))

        let owner = try volume.entry(id: 16)
        var thread = Fixture.thread(id: owner.id, parent: owner.parentID, name: owner.name)
        thread[8] = 4
        let valid = try HFSBTreeWriter.build(rows + [thread], kind: .catalog, template: template, blockSize: 512)
        XCTAssertEqual(valid.count, template.count)
        store(valid, extents: volume.catalogExtents, into: &source)
        let copy = try HFSVolume(data: HFSVolume(data: source).addingFiles([file], modifiedAt: date))
        XCTAssertEqual(try copy.entry(id: 32).name, file.name)

        rows[fileIndex][body + 2] &= ~UInt8(2)
        let unexpectedThread = try HFSBTreeWriter.build(rows + [thread], kind: .catalog,
                                                       template: template, blockSize: 512)
        store(unexpectedThread, extents: volume.catalogExtents, into: &source)
        XCTAssertThrowsError(try HFSVolume(data: source).addingFiles([file], modifiedAt: date))
    }

    func testNativeNameCompositionAndHFSCaseFolding() throws {
        XCTAssertEqual(try HFSName("Cafe\u{0301}").bytes, try HFSName("Caf\u{00e9}").bytes)
        XCTAssertEqual(try HFSName("\u{00c4}").sortKey, try HFSName("\u{00e4}").sortKey)
        XCTAssertNotEqual(try HFSName("Cafe").sortKey, try HFSName("Caf\u{00e9}").sortKey)
    }

    func testNativeImportPersistsLargeForkMetadataAndNeverOverwrites() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Import-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: root) }
            catch { XCTFail("Private import test cleanup failed: \(error)") }
        }
        let native = root.appendingPathComponent("Caf\u{00e9}:Notes")
        let bytes = Data("Native data fork".utf8)
        try MediaIO.create(bytes, at: native)
        let resource = Data(repeating: 0x51, count: 363_104)
        let info = Data("TEXTDEMO".utf8) + Data(repeating: 0, count: 24)
        for (name, data) in [("com.apple.ResourceFork", resource), ("com.apple.FinderInfo", info)] {
            let result = data.withUnsafeBytes { setxattr(native.path, name, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) }
            XCTAssertEqual(result, 0, name)
        }
        try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: native.path)
        let imported = try XCTUnwrap(HFSImport.readFiles([native]).first)
        XCTAssertEqual(imported.name, "Caf\u{00e9}/Notes")
        XCTAssertEqual(imported.dataFork, bytes)
        XCTAssertEqual(imported.resourceFork, resource)
        XCTAssertEqual(imported.finderInfo, info)
        XCTAssertEqual(imported.modifiedAt, date)
        let original = try sourceImage()
        let inputImage = root.appendingPathComponent("Original.img")
        try MediaIO.create(original, at: inputImage)
        let output = root.appendingPathComponent("Modified.img")
        let volume = try HFSVolume(data: original)
        let copy = try HFSImport.addFiles([native], to: volume, directoryID: 17, savingTo: output)
        let added = try copy.entry(id: 32)
        XCTAssertEqual(added.parentID, 17)
        XCTAssertEqual(try copy.data(for: added, fork: .resource), resource)
        XCTAssertEqual(try MediaIO.readImage(output), copy.sectorData)
        XCTAssertEqual(try MediaIO.readImage(inputImage), original)
        XCTAssertThrowsError(try HFSImport.addFiles([native], to: volume, savingTo: inputImage))
        XCTAssertThrowsError(try HFSImport.addFiles([native], to: volume, savingTo: output))
        XCTAssertEqual(try MediaIO.readImage(inputImage), original)
        XCTAssertEqual(try HFSImport.readFiles([native]).first?.resourceFork, resource)
    }

    func testNativeImportRejectsDirectoriesSymlinksAndOversizedBatchBeforeSaving() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Import-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: root) }
            catch { XCTFail("Private import test cleanup failed: \(error)") }
        }
        let native = root.appendingPathComponent("Native")
        try MediaIO.create(Data([1, 2, 3]), at: native)
        let link = root.appendingPathComponent("Symbolic")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: native)
        XCTAssertThrowsError(try HFSImport.readFiles([link]))
        XCTAssertThrowsError(try HFSImport.readFiles([root]))
        XCTAssertThrowsError(try HFSImport.readFiles([native], maximumTotalBytes: 2))
        let output = root.appendingPathComponent("Never Created.img")
        XCTAssertThrowsError(try HFSImport.addFiles([native, link], to: HFSVolume(data: sourceImage()), savingTo: output))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testUserProvidedImageInsertionWithoutMountingWhenEnabled() throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_INSERTION_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_INSERTION_SAMPLE for read-only source-file / in-memory insertion validation.")
        }
        let original = try Data(contentsOf: URL(fileURLWithPath: path))
        let volume = try HFSVolume(data: original)
        let file = HFSFileToImport(name: "MacFloppy Write Test", dataFork: Data("Read-only source; new image only".utf8),
                                   resourceFork: Data(repeating: 0x51, count: 512), createdAt: date, modifiedAt: date)
        let copy = try HFSVolume(data: volume.addingFiles([file], modifiedAt: date))
        let imported = try XCTUnwrap(copy.entries.first { $0.name == file.name })
        XCTAssertEqual(try copy.data(for: imported), file.dataFork)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), original)
        try HFSBTreeWriter.validate(catalog(copy), kind: .catalog)
    }

    private func sourceImage() throws -> Data {
        var source = Fixture.image()
        let volume = try HFSVolume(data: source)
        let tree = try catalog(volume)
        var rows = try BTree(data: tree).records.map(\.bytes)
        for index in rows.indices {
            let reader = Binary(bytes: rows[index])
            let body = (Int(try reader.u8(0)) + 2) & ~1
            if try reader.u8(body) == 1 {
                let id = try reader.u32(body + 6)
                rows[index].put16(id == 2 ? 2 : 1, at: body + 4)
            }
        }
        rows.append(Fixture.thread(id: 17, parent: 2, name: "Folder"))
        let rebuilt = try HFSBTreeWriter.build(rows, kind: .catalog, template: tree, blockSize: 512)
        XCTAssertEqual(rebuilt.count, 2048)
        let extents = [Extent(start: 2, count: 3), Extent(start: 10, count: 1)]
        store(rebuilt, extents: extents, into: &source)
        source.put32(UInt32(rebuilt.count), at: 1170)
        source.putExtent(start: 2, count: 3, at: 1174)
        source.putExtent(start: 10, count: 1, at: 1178)
        source[1536 + 10 / 8] |= UInt8(0x80 >> (10 % 8))
        let overflow = try HFSVolume.read(source, extents: [Extent(start: 0, count: 2)], size: 1024,
                                          blockSize: 512, allocationStart: 2048)
        let repaired = try HFSBTreeWriter.build(BTree(data: overflow).records.map(\.bytes), kind: .extents,
                                                template: overflow, blockSize: 512)
        store(repaired, extents: [Extent(start: 0, count: 2)], into: &source)
        updateCounts(&source)
        return source
    }

    private func fragmentedImage() throws -> Data {
        var source = try sourceImage()
        let original = try HFSVolume(data: source)
        let old = try HFSVolume.read(source, extents: [Extent(start: 0, count: 2)], size: 1024,
                                     blockSize: 512, allocationStart: 2048)
        let originalRows = try BTree(data: old).records.map(\.bytes)
        var blocks = 32
        var badBlocks: [Int] = []
        var tree = Data()
        for _ in 0..<8 {
            badBlocks = Array(stride(from: 12 + blocks, to: original.totalAllocationBlocks, by: 2))
            var rows = originalRows
            for index in stride(from: 0, to: badBlocks.count, by: 3) {
                var row = Data(repeating: 0, count: 20)
                row[0] = 7
                row.put32(5, at: 2)
                row.put16(UInt16(index), at: 6)
                for offset in 0..<min(3, badBlocks.count - index) {
                    row.putExtent(start: badBlocks[index + offset], count: 1, at: 8 + offset * 4)
                }
                rows.append(row)
            }
            tree = try HFSBTreeWriter.build(rows, kind: .extents, template: old, blockSize: 512)
            if blocks == tree.count / 512 { break }
            blocks = tree.count / 512
        }
        XCTAssertEqual(tree.count, blocks * 512)
        store(tree, extents: [Extent(start: 12, count: blocks)], into: &source)
        source.put32(UInt32(tree.count), at: 1154)
        source.putExtent(start: 12, count: blocks, at: 1158)
        source.putExtent(start: 0, count: 0, at: 1162)
        source[1536] &= 0x3f
        for block in Array(12..<(12 + blocks)) + badBlocks {
            source[1536 + block / 8] |= UInt8(0x80 >> (block % 8))
        }
        updateCounts(&source)
        try HFSVolume(data: source).validateWriteAllocation()
        return source
    }

    private func catalog(_ volume: HFSVolume) throws -> Data {
        try HFSVolume.read(volume.sectorData, extents: volume.catalogExtents,
                           size: Int(Binary(bytes: volume.sectorData).u32(1170)),
                           blockSize: volume.allocationBlockSize, allocationStart: volume.allocationStart)
    }

    private func store(_ bytes: Data, extents: [Extent], into source: inout Data) {
        var offset = 0
        for extent in extents {
            let count = extent.count * 512
            let start = 2048 + extent.start * 512
            source.replaceSubrange(start..<(start + count), with: bytes.subdata(in: offset..<(offset + count)))
            offset += count
        }
    }

    private func updateCounts(_ source: inout Data) {
        let free = (0..<2874).filter { source[1536 + $0 / 8] & UInt8(0x80 >> ($0 % 8)) == 0 }.count
        source.put16(UInt16(free), at: 1058)
        source.put16(1, at: 1036)
        source.put16(1, at: 1106)
        source.put32(2, at: 1108)
        source.put32(1, at: 1112)
        source.replaceSubrange((source.count - 1024)..<(source.count - 512), with: source.subdata(in: 1024..<1536))
    }
}
