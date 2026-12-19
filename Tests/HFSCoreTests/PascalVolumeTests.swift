import XCTest
@testable import HFSCore
import FloppyIO

final class PascalVolumeTests: XCTestCase {
    private func image(littleEndian: Bool = false) -> Data {
        var data = Data(repeating: 0, count: 800 * 512)
        func put(_ value: Int, at offset: Int) {
            data[offset] = UInt8((littleEndian ? value : value >> 8) & 255)
            data[offset + 1] = UInt8((littleEndian ? value >> 8 : value) & 255)
        }
        func name(_ value: String, at offset: Int) {
            let bytes = Array(value.utf8)
            data[offset] = UInt8(bytes.count)
            data.replaceSubrange((offset + 1)..<(offset + 1 + bytes.count), with: bytes)
        }
        let directory = 2 * 512
        put(6, at: directory + 2)
        name("PREBOOT", at: directory + 6)
        put(800, at: directory + 14)
        put(2, at: directory + 16)
        let first = directory + 26
        put(6, at: first)
        put(8, at: first + 2)
        put(5, at: first + 4)
        name("A/B.OBJ", at: first + 6)
        put(3, at: first + 22)
        let second = first + 26
        put(9, at: second)
        put(10, at: second + 2)
        put(5, at: second + 4)
        name("DATA", at: second + 6)
        put(512, at: second + 22)
        data[6 * 512] = 0x41
        data[7 * 512 + 2] = 0x42
        data[9 * 512] = 0x43
        return data
    }

    func testReadsBothByteOrdersAndPartialLastBlock() throws {
        for little in [false, true] {
            let raw = image(littleEndian: little)
            for data in [raw, Fixture.diskCopyImage(sectors: raw, withTags: true)] {
                XCTAssertTrue(PascalVolume.recognizes(data))
                let volume = try PascalVolume(data: data)
                XCTAssertEqual(volume.name, "PREBOOT")
                XCTAssertEqual(volume.entries.map(\.name), ["A/B.OBJ", "DATA"])
                let first = try volume.data(for: volume.entries[0])
                XCTAssertEqual(first.count, 515)
                XCTAssertEqual(first.first, 0x41)
                XCTAssertEqual(first.last, 0x42)
                XCTAssertEqual(try volume.data(for: volume.entries[1]).count, 512)
            }
        }
    }

    func testCreatesBlankImagesAtBothSupportedCapacities() throws {
        for capacity in [PascalFloppyCapacity.singleSided400K, .doubleSided800K] {
            let image = try PascalVolume.blankImage(name: "PASCAL", capacity: capacity)
            let volume = try PascalVolume(data: image)
            XCTAssertEqual(image.count, capacity.rawValue)
            XCTAssertEqual(volume.name, "PASCAL")
            XCTAssertTrue(volume.entries.isEmpty)
            XCTAssertTrue(volume.supportsEditing)
        }
    }

    func testBlankImageRejectsInvalidVolumeNames() {
        XCTAssertThrowsError(try PascalVolume.blankImage(name: "Untitled"))
        XCTAssertThrowsError(try PascalVolume.blankImage(name: "PASCAL\u{7f}"))
        XCTAssertThrowsError(try PascalVolume.blankImage(name: "💾"))
    }

    func testRejectsDamagedExtentsSizesAndCatalog() throws {
        let first = 2 * 512 + 26
        let second = first + 26
        var overlap = image()
        overlap.put16(7, at: second)
        var outOfBounds = image()
        outOfBounds.put16(801, at: first + 2)
        var badSize = image()
        badSize.put16(513, at: first + 22)
        var badName = image()
        badName[first + 6] = 16
        var badCount = image()
        badCount.put16(79, at: 2 * 512 + 16)
        for data in [overlap, outOfBounds, badSize, badName, badCount] {
            XCTAssertTrue(PascalVolume.recognizes(data))
            XCTAssertThrowsError(try PascalVolume(data: data))
        }
    }

    func testReadsUntypedAndEmptyFiles() throws {
        var data = image()
        let first = 2 * 512 + 26
        let second = first + 26
        data.put16(0, at: first + 4)
        data.put16(9, at: second + 2)
        data.put16(0, at: second + 22)
        let volume = try PascalVolume(data: data)
        XCTAssertEqual(try volume.data(for: volume.entries[0]).count, 515)
        XCTAssertEqual(try volume.data(for: volume.entries[1]), Data())
    }

    func testAddsFilesAndSupportsClipboardCopies() throws {
        let original = image()
        let volume = try PascalVolume(data: original)
        let contents = Data(repeating: 0x5a, count: 513)
        let staged = try volume.addingFiles([
            PascalFileItem(name: "NEW.DATA", data: contents),
            PascalFileItem(name: "EMPTY", data: Data())
        ])
        let edited = try PascalVolume(data: staged)
        XCTAssertEqual(edited.entries.map(\.name), ["A/B.OBJ", "DATA", "NEW.DATA", "EMPTY"])
        XCTAssertEqual(try edited.data(for: edited.entries[0]), try volume.data(for: volume.entries[0]))
        XCTAssertEqual(try edited.data(for: edited.entries[2]), contents)
        XCTAssertEqual(try edited.data(for: edited.entries[3]), Data())

        let copied = try edited.copiedItems(ids: [3])
        let pasted = try PascalVolume(data: edited.addingCopiedItems(copied))
        XCTAssertEqual(pasted.entries.last?.name, "NEW.DATA copy")
        XCTAssertEqual(try pasted.data(for: try XCTUnwrap(pasted.entries.last)), contents)
    }

    func testPascalImportRejectsFoldersAndResourceForks() throws {
        let volume = try PascalVolume(data: image())
        let folder = HFSCopiedItem(name: "Folder", isDirectory: true, isLocked: false,
                                   finderInfo: Data(repeating: 0, count: 32),
                                   createdAt: .distantPast, modifiedAt: .distantPast,
                                   data: Data(), resource: Data(), children: [])
        let resourceFork = HFSCopiedItem(name: "File", isDirectory: false, isLocked: false,
                                         finderInfo: Data(repeating: 0, count: 32),
                                         createdAt: .distantPast, modifiedAt: .distantPast,
                                         data: Data([1]), resource: Data([2]), children: [])
        XCTAssertThrowsError(try volume.addingCopiedItems([folder]))
        XCTAssertThrowsError(try volume.addingCopiedItems([resourceFork]))
        XCTAssertThrowsError(try volume.addingFiles([PascalFileItem(name: "TOO-LONG-FILENAME", data: Data())]))
    }

    func testTaggedPascalImageRemainsReadOnly() throws {
        let volume = try PascalVolume(data: Fixture.diskCopyImage(sectors: image(), withTags: true))
        XCTAssertFalse(volume.supportsEditing)
        XCTAssertThrowsError(try volume.addingFiles([PascalFileItem(name: "NEW", data: Data([1]))]))
    }

    func testEditsUntaggedDiskCopyAndRebuildsChecksum() throws {
        let original = Fixture.diskCopyImage(sectors: image(), withTags: false)
        let volume = try PascalVolume(data: original)
        let edited = try volume.addingFiles([PascalFileItem(name: "NEW", data: Data([1, 2, 3]))])
        XCTAssertEqual(try DiskImageInspection(data: edited).format, .diskCopy42)
        let reopened = try PascalVolume(data: edited)
        XCTAssertEqual(try reopened.data(for: try XCTUnwrap(reopened.entries.last)), Data([1, 2, 3]))
    }

    func testAddingFilesPreservesLittleEndianDirectory() throws {
        let volume = try PascalVolume(data: image(littleEndian: true))
        let edited = try PascalVolume(data: volume.addingFiles([
            PascalFileItem(name: "NEW", data: Data([4, 5]))
        ]))
        XCTAssertEqual(try edited.data(for: try XCTUnwrap(edited.entries.last)), Data([4, 5]))
    }

    func testInspectionDistinguishesDataAndBlankAndRejectsBadChecksum() throws {
        var data = Data(repeating: 0, count: 409_600)
        XCTAssertFalse(try DiskImageInspection(data: data).hasData)
        data[0] = 1
        let inspection = try DiskImageInspection(data: data)
        XCTAssertTrue(inspection.hasData)
        XCTAssertFalse(inspection.hasMacintoshSignature)
        var damaged = Fixture.diskCopyImage(sectors: image(), withTags: true)
        damaged[84 + 12] ^= 1
        XCTAssertThrowsError(try DiskImageInspection(data: damaged))
    }

    func testSelectiveAndPromisedExportPreservesBytesAndRefusesOverwrite() throws {
        let volume = try PascalVolume(data: image())
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        let selected = parent.appendingPathComponent("selected")
        try ReadOnlyExport.exportItems(volume, ids: [1], to: selected)
        let exported = selected.appendingPathComponent("A:B.OBJ")
        XCTAssertEqual(try Data(contentsOf: exported), try volume.data(for: volume.entries[0]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: selected.path), ["A:B.OBJ"])
        XCTAssertThrowsError(try ReadOnlyExport.exportItems(volume, ids: [1], to: selected))
        let promised = parent.appendingPathComponent("promise")
        try ReadOnlyExport.exportItem(volume, id: 2, to: promised)
        XCTAssertEqual(try Data(contentsOf: promised), try volume.data(for: volume.entries[1]))
        XCTAssertThrowsError(try ReadOnlyExport.exportItem(volume, id: 2, to: promised))
    }

    func testProvidedMacWorksBootImageWhenEnabled() throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_PASCAL_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_PASCAL_SAMPLE to the MacWorks 3.0 boot image.")
        }
        let original = try Data(contentsOf: URL(fileURLWithPath: path))
        let volume = try PascalVolume(data: original)
        XCTAssertEqual(volume.name, "PREBOOT")
        XCTAssertEqual(volume.entries.count, 11)
        let entry = try XCTUnwrap(volume.entries.first { $0.name == "BOOTFILES.DATA" })
        let bytes = try volume.data(for: entry)
        XCTAssertEqual(bytes, original.subdata(in: (84 + 428 * 512)..<(84 + 429 * 512)))
        XCTAssertTrue(bytes.starts(with: Data("-REVC/STUB.OBJ".utf8)))
    }
}
