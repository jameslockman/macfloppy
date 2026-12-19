import XCTest
@testable import HFSCore
import FloppyIO

final class LisaDesktopTests: XCTestCase {
    private struct TestVolume: ReadOnlyDiskVolume {
        let name = "Test"
        let formatDescription = "Lisa OS 3"
        let entries: [ReadOnlyEntry]
        let contents: [Int: Data]

        func data(for entry: ReadOnlyEntry) throws -> Data {
            guard let data = contents[entry.id] else { throw LisaError.invalid("missing test file") }
            return data
        }
    }

    private func record(parent: UInt32, id: UInt32, kind: UInt16, tool: UInt32 = 0, name: String) -> Data {
        let bytes = Data(name.utf8)
        var result = Data(repeating: 0, count: 56 + bytes.count)
        result.put32(parent, at: 0)
        result.put16(UInt16(bytes.count), at: 4)
        result.put16(56, at: 6)
        result.put32(id, at: 8)
        result.put16(kind, at: 12)
        result.put32(tool, at: 42)
        result.replaceSubrange(56..<result.count, with: bytes)
        return result
    }

    private func catalog(_ records: [Data], multiplePages: Bool = false) -> Data {
        let pageSize = 2048
        var data = Data(repeating: 0, count: 512 + pageSize * (multiplePages ? 3 : 1))
        data.put16(0x9999, at: 0)
        data[2] = 1
        data.put32(512, at: 8)
        data.put32(UInt32(records.count), at: 16)
        data.put16(UInt16(pageSize), at: 20)
        data.put16(multiplePages ? 2 : 1, at: 32)
        data.put32(512, at: 34)
        data.put16(0x9797, at: 0x42)
        func putPage(_ start: Int, type: UInt16, records: [Data], next: UInt32 = .max) {
            let descriptor = start + pageSize - 12
            data.put16(UInt16(records.count), at: descriptor)
            data.put16(type, at: descriptor + 2)
            data.put32(.max, at: descriptor + 4)
            data.put32(next, at: descriptor + 8)
            var position = 0
            for (index, record) in records.enumerated() {
                data.put16(UInt16(position), at: descriptor - 2 - index * 2)
                data.replaceSubrange((start + position)..<(start + position + record.count), with: record)
                position += record.count
            }
            data.put16(UInt16(position), at: descriptor - 2 - records.count * 2)
        }
        if multiplePages {
            var pointer = Data(repeating: 0, count: 4)
            pointer.put32(UInt32(512 + pageSize), at: 0)
            putPage(512, type: 0x9797, records: [pointer])
            let split = records.count / 2
            putPage(512 + pageSize, type: 0x9999, records: Array(records[..<split]),
                    next: UInt32(512 + pageSize * 2))
            putPage(512 + pageSize * 2, type: 0x9999, records: Array(records[split...]))
        } else {
            putPage(512, type: 0x9999, records: records)
        }
        return data
    }

    func testDesktopHierarchyExtractionAndRawFiles() throws {
        let records = [
            record(parent: 0, id: 1, kind: 25, name: "Diskette"),
            record(parent: 1, id: 101, kind: 4, tool: 3, name: "Report"),
            record(parent: 1, id: 102, kind: 4, tool: 3, name: "Unsaved"),
            record(parent: 1, id: 103, kind: 24, tool: 4, name: "Drawing"),
            record(parent: 1, id: 104, kind: 4, tool: 42, name: "Unknown"),
            record(parent: 1, id: 105, kind: 5, tool: 4, name: "Drawing Paper"),
            record(parent: 0, id: 2, kind: 6, name: "Wastebasket"),
            record(parent: 0, id: 3, kind: 17, name: "Clipboard")
        ]
        let rawNames = ["{!CATALOG}", "{D101T3}", "{T4}OBJ", "{T4}MENUS.TEXT", "{D102T3}"]
        var rawEntries = rawNames.enumerated().map {
            ReadOnlyEntry(id: $0.offset + 1, parentID: $0.offset == 4 ? 9 : 0, name: $0.element,
                          isDirectory: false, size: 1, fileID: nil)
        }
        rawEntries.append(ReadOnlyEntry(id: 9, parentID: 0, name: "Other",
                                        isDirectory: true, size: 0, fileID: nil))
        let raw = TestVolume(entries: rawEntries, contents: [
            1: catalog(records, multiplePages: true), 2: Data([1, 2]),
            3: Data([3]), 4: Data([4]), 5: Data([5])
        ])
        let desktop = try XCTUnwrap(LisaDesktopVolume(volume: raw))
        let disk = try XCTUnwrap(desktop.entries.first { $0.name == "Diskette" })
        let report = try XCTUnwrap(desktop.entries.first { $0.name == "Report" })
        let unsaved = try XCTUnwrap(desktop.entries.first { $0.name == "Unsaved" })
        let drawing = try XCTUnwrap(desktop.entries.first { $0.name == "Drawing" })
        let clipboard = try XCTUnwrap(desktop.entries.first { $0.name == "Clipboard" })
        let unknown = try XCTUnwrap(desktop.entries.first { $0.name == "Unknown" })
        let paper = try XCTUnwrap(desktop.entries.first { $0.name == "Drawing Paper" })
        XCTAssertEqual(report.parentID, disk.id)
        XCTAssertFalse(report.isDirectory)
        XCTAssertEqual(try desktop.data(for: report), Data([1, 2]))
        XCTAssertFalse(unsaved.isExtractable)
        XCTAssertEqual(unsaved.typeDescription, "LisaCalc document")
        XCTAssertEqual(clipboard.typeDescription, "Clipboard")
        XCTAssertEqual(desktop.icons[unsaved.id], .document(tool: .calc, stationery: false))
        XCTAssertEqual(desktop.icons[clipboard.id], .clipboard)
        XCTAssertEqual(desktop.icons[unknown.id], .document(tool: nil, stationery: false))
        XCTAssertEqual(desktop.icons[paper.id], .document(tool: nil, stationery: true))
        XCTAssertFalse(clipboard.isExtractable)
        XCTAssertEqual(unknown.typeDescription, "Document (tool 42)")
        XCTAssertEqual(paper.typeDescription, "Drawing stationery")
        XCTAssertTrue(drawing.isDirectory)
        XCTAssertEqual(Set(desktop.entries.filter { $0.parentID == drawing.id }.map(\.name)),
                       ["{T4}OBJ", "{T4}MENUS.TEXT"])

        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        let output = parent.appendingPathComponent("selection")
        try ReadOnlyExport.exportItems(desktop, ids: [disk.id], to: output)
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("Diskette/Report")), Data([1, 2]))
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("Diskette/Drawing/{T4}OBJ")), Data([3]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.appendingPathComponent("Diskette/Unsaved").path))
        XCTAssertThrowsError(try ReadOnlyExport.exportItems(desktop, ids: [unsaved.id],
                                                            to: parent.appendingPathComponent("missing")))
        let rawOutput = parent.appendingPathComponent("raw")
        try ReadOnlyExport.exportItems(raw, ids: [2], to: rawOutput)
        XCTAssertEqual(try Data(contentsOf: rawOutput.appendingPathComponent("{D101T3}")), Data([1, 2]))
    }

    func testCatalogRejectsDamageAndCycles() throws {
        let records = [record(parent: 0, id: 1, kind: 25, name: "Diskette")]
        var invalidOffset = catalog(records)
        invalidOffset.put16(2040, at: 512 + 2048 - 14)
        XCTAssertThrowsError(try LisaDesktopCatalog.read(invalidOffset))
        var cyclic = catalog(records)
        cyclic.put32(512, at: 512 + 2048 - 4)
        XCTAssertThrowsError(try LisaDesktopCatalog.read(cyclic))
        XCTAssertTrue(try LisaDesktopCatalog.read(catalog([])).isEmpty)
        let duplicate = catalog(records + records)
        let catalogEntry = ReadOnlyEntry(id: 1, parentID: 0, name: "{!CATALOG}",
                                         isDirectory: false, size: duplicate.count, fileID: nil)
        XCTAssertThrowsError(try LisaDesktopVolume(volume: TestVolume(entries: [catalogEntry], contents: [1: duplicate])))
        let missingParent = catalog([record(parent: 99, id: 1, kind: 4, name: "Orphan")])
        XCTAssertThrowsError(try LisaDesktopVolume(volume: TestVolume(entries: [catalogEntry], contents: [1: missingParent])))
        let missing = TestVolume(entries: [], contents: [:])
        XCTAssertNil(try LisaDesktopVolume(volume: missing))
    }

    func testAmbiguousAndMissingToolNamesAreNotGuessed() throws {
        let records = [
            record(parent: 0, id: 1, kind: 25, name: "Diskette"),
            record(parent: 1, id: 101, kind: 24, tool: 3, name: "First Tool"),
            record(parent: 1, id: 102, kind: 24, tool: 3, name: "Other Tool"),
            record(parent: 1, id: 103, kind: 4, tool: 3, name: "Ambiguous"),
            record(parent: 1, id: 104, kind: 4, name: "Unspecified"),
            record(parent: 1, id: 105, kind: 99, name: "Unrecognized")
        ]
        let catalogEntry = ReadOnlyEntry(id: 1, parentID: 0, name: "{!CATALOG}",
                                         isDirectory: false, size: 0, fileID: nil)
        let raw = TestVolume(entries: [catalogEntry], contents: [1: catalog(records)])
        let desktop = try XCTUnwrap(LisaDesktopVolume(volume: raw))
        XCTAssertEqual(desktop.entries.first { $0.name == "Ambiguous" }?.typeDescription, "Document (tool 3)")
        let ambiguous = try XCTUnwrap(desktop.entries.first { $0.name == "Ambiguous" })
        XCTAssertEqual(desktop.icons[ambiguous.id], .document(tool: nil, stationery: false))
        XCTAssertEqual(desktop.entries.first { $0.name == "Unspecified" }?.typeDescription, "Document")
        XCTAssertEqual(desktop.entries.first { $0.name == "Unrecognized" }?.typeDescription, "Object (kind 99)")
    }

    func testStandardDocumentIconsAndConflictingToolNames() {
        let tools: [(Int, String, LisaDesktopToolIcon)] = [
            (1, "LisaWrite", .write), (2, "LisaGraph", .graph), (3, "LisaCalc", .calc),
            (4, "LisaDraw", .draw), (5, "LisaList", .list), (8, "LisaProject", .project),
            (10, "LisaTerminal", .terminal)
        ]
        for (number, name, expected) in tools {
            let object = LisaDesktopObject(parent: 0, id: 101, kind: 4, tool: number, name: "Document")
            XCTAssertEqual(object.icon(toolNames: [:]), .document(tool: expected, stationery: false))
            XCTAssertEqual(object.icon(toolNames: [number: ["Other Tool"]]),
                           .document(tool: nil, stationery: false))

            let application = LisaDesktopObject(parent: 0, id: 1, kind: 24, tool: number, name: name)
            XCTAssertEqual(application.standardToolIcon(toolNames: [number: [name]]), expected)
            XCTAssertNil(application.standardToolIcon(toolNames: [number: ["Other Tool"]]))
        }
        let stationery = LisaDesktopObject(parent: 0, id: 101, kind: 5, tool: 1, name: "Paper")
        XCTAssertEqual(stationery.icon(toolNames: [1: ["LisaWrite"]]),
                       .document(tool: .write, stationery: true))
    }

    func testSinglePageDesktopCatalogInsertAndDelete() throws {
        var original = catalog([
            record(parent: 0, id: 1, kind: 25, name: "Diskette"),
            record(parent: 1, id: 101, kind: 4, tool: 3, name: "Report")
        ])
        original.put32(102, at: 52)
        let incoming = record(parent: 9, id: 500, kind: 4, tool: 3, name: "Alpha")
        let (inserted, id) = try LisaDesktopCatalog.insertingDocument(incoming, into: original, parentID: 1)
        XCTAssertEqual(id, 102)
        XCTAssertEqual(try LisaDesktopCatalog.read(inserted).map(\.name), ["Diskette", "Alpha", "Report"])
        XCTAssertEqual(try Binary(bytes: inserted).u32(52), 103)
        let removed = try LisaDesktopCatalog.deletingDocument(id: id, from: inserted)
        XCTAssertEqual(try LisaDesktopCatalog.read(removed).map(\.name), ["Diskette", "Report"])
        XCTAssertEqual(try Binary(bytes: removed).u32(52), 103)
        XCTAssertThrowsError(try LisaDesktopCatalog.deletingDocument(id: 1, from: removed))
        XCTAssertThrowsError(try LisaDesktopCatalog.insertingDocument(incoming, into: original, parentID: 999))
        XCTAssertThrowsError(try LisaDesktopCatalog.insertingDocument(incoming, into: original, parentID: 101))
        let punctuation = record(parent: 1, id: 501, kind: 4, name: "Some-name")
        XCTAssertThrowsError(try LisaDesktopCatalog.insertingDocument(punctuation, into: original, parentID: 1))
        XCTAssertThrowsError(try LisaDesktopCatalog.insertingDocument(incoming,
            into: catalog([record(parent: 0, id: 1, kind: 25, name: "Diskette")], multiplePages: true),
            parentID: 1))
    }

    func testProvidedDesktopSnapshotsWhenEnabled() throws {
        guard let directory = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_DESKTOP_SAMPLES"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_DESKTOP_SAMPLES to the Lisa snapshot folder.")
        }
        let cases: [(String, String, String?, Bool)] = [
            ("03-edit.dc42", "Test one", "{D104T3}", true),
            ("03-edit copy.dc42", "Renamed Test", "{D104T3}", true),
            ("04-trash.dc42", "Test one", "{D104T3}", true),
            ("08-second-empty.dc42", "Second Calc", nil, false),
            ("09-second-saved.dc42", "Second Calc", "{D105T3}", true),
            ("10-second-renamed.dc42", "B", "{D105T3}", true),
            ("12-after-delete-saved.dc42", "Replacement", "{D105T3}", true)
        ]
        for (filename, name, rawName, extractable) in cases {
            let url = URL(fileURLWithPath: directory).appendingPathComponent(filename)
            let original = try Data(contentsOf: url)
            let raw = try LisaVolume(data: original)
            let desktop = try XCTUnwrap(LisaDesktopVolume(volume: raw), filename)
            let entry = try XCTUnwrap(desktop.entries.first { $0.name == name }, filename)
            XCTAssertEqual(entry.isExtractable, extractable, filename)
            XCTAssertEqual(entry.typeDescription, "LisaCalc document", filename)
            if let rawName {
                let rawEntry = try XCTUnwrap(raw.entries.first { $0.name == rawName }, filename)
                XCTAssertEqual(try desktop.data(for: entry), try raw.data(for: rawEntry), filename)
            }
            if filename == "04-trash.dc42" {
                let trash = try XCTUnwrap(desktop.entries.first { $0.name == "Wastebasket" })
                XCTAssertEqual(entry.parentID, trash.id)
            }
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
        let deletedURL = URL(fileURLWithPath: directory).appendingPathComponent("05-delete.dc42")
        let deleted = try LisaVolume(data: Data(contentsOf: deletedURL))
        XCTAssertFalse(try XCTUnwrap(LisaDesktopVolume(volume: deleted)).entries.contains { $0.name == "Test one" })
    }

    func testCopyUnsavedOfficeDocumentWhenEnabled() throws {
        guard let directory = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_DESKTOP_SAMPLES"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_DESKTOP_SAMPLES to the Lisa snapshot folder.")
        }
        let folder = URL(fileURLWithPath: directory)
        let source = try Data(contentsOf: folder.appendingPathComponent("08-second-empty.dc42"))
        let desktop = try XCTUnwrap(LisaDesktopVolume(volume: LisaVolume(data: source)))
        let entry = try XCTUnwrap(desktop.entries.first { $0.name == "Second Calc" })
        let snapshot = try LisaVolume.snapshotDesktopDocument(in: source, entryID: entry.id)
        XCTAssertTrue(snapshot.files.isEmpty)
        let target = try Data(contentsOf: folder.appendingPathComponent("14-before copy target.dc42"))
        let targetDesktop = try XCTUnwrap(LisaDesktopVolume(volume: LisaVolume(data: target)))
        let copy = try LisaVolume.addingDesktopDocument(snapshot, to: target,
                                                        parentEntryID: try XCTUnwrap(targetDesktop.diskEntryID))
        let copiedDesktop = try XCTUnwrap(LisaDesktopVolume(volume: LisaVolume(data: copy)))
        let copied = try XCTUnwrap(copiedDesktop.entries.first { $0.name == "Second Calc" })
        XCTAssertFalse(copied.isExtractable)
        XCTAssertEqual(copied.typeDescription, entry.typeDescription)
        XCTAssertThrowsError(try LisaVolume.addingDesktopDocuments(
            [snapshot, snapshot], to: target, parentEntryID: try XCTUnwrap(targetDesktop.diskEntryID)))
    }

    func testLisaEmCrossVolumeCopyReferenceWhenEnabled() throws {
        guard let directory = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_COPY_SAMPLES"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_COPY_SAMPLES to the LisaEm copy snapshot folder.")
        }
        func load(_ filename: String) throws -> (LisaVolume, LisaDesktopVolume) {
            let url = URL(fileURLWithPath: directory).appendingPathComponent(filename)
            let raw = try LisaVolume(data: Data(contentsOf: url))
            return (raw, try XCTUnwrap(LisaDesktopVolume(volume: raw)))
        }
        let (sourceBefore, sourceDesktopBefore) = try load("13-before copy source.dc42")
        let (_, targetDesktopBefore) = try load("14-before copy target.dc42")
        let (_, sourceDesktopAfter) = try load("15-after copy source.dc42")
        let (targetAfter, targetDesktopAfter) = try load("16-after copy target.dc42")

        XCTAssertFalse(targetDesktopBefore.entries.contains { $0.name == "Third Calc" })
        let original = try XCTUnwrap(sourceDesktopBefore.entries.first { $0.name == "Third Calc" })
        let retained = try XCTUnwrap(sourceDesktopAfter.entries.first { $0.name == "Third Calc" })
        let copied = try XCTUnwrap(targetDesktopAfter.entries.first { $0.name == "Third Calc" })
        XCTAssertEqual(copied.typeDescription, "LisaCalc document")
        XCTAssertEqual(try sourceDesktopBefore.data(for: original), try sourceDesktopAfter.data(for: retained))
        XCTAssertEqual(try sourceDesktopBefore.data(for: original), try targetDesktopAfter.data(for: copied))

        let sourceFile = try XCTUnwrap(sourceBefore.entries.first { $0.name == "{D106T3}" })
        let targetFile = try XCTUnwrap(targetAfter.entries.first { $0.name == "{D105T3}" })
        XCTAssertEqual(try sourceBefore.data(for: sourceFile), try targetAfter.data(for: targetFile))
        let sourceImage = try Data(contentsOf: URL(fileURLWithPath: directory)
            .appendingPathComponent("13-before copy source.dc42"))
        let snapshot = try LisaFilesystemEditing.snapshotFile(named: sourceFile.name, from: sourceImage)
        XCTAssertEqual(snapshot.contents, try sourceBefore.data(for: sourceFile))
        XCTAssertEqual(snapshot.hint.count, 512)
        XCTAssertEqual(snapshot.catalogRecord.count, 64)
        let document = try LisaVolume.snapshotDesktopDocument(in: sourceImage, entryID: original.id)
        XCTAssertEqual(document.files.count, 1)
        XCTAssertEqual(document.files[0].contents, try sourceBefore.data(for: sourceFile))
        let encoded = try PropertyListEncoder().encode(document)
        let decoded = try PropertyListDecoder().decode(LisaDocumentSnapshot.self, from: encoded)
        XCTAssertEqual(decoded.record, document.record)
        XCTAssertEqual(decoded.files[0].contents, document.files[0].contents)
        let targetImage = try Data(contentsOf: URL(fileURLWithPath: directory)
            .appendingPathComponent("14-before copy target.dc42"))
        var damagedHint = snapshot.hint
        damagedHint[1] ^= 1
        let invalid = LisaFilesystemEditing.FileSnapshot(name: snapshot.name, contents: snapshot.contents,
                                                         hint: damagedHint, catalogRecord: snapshot.catalogRecord)
        XCTAssertThrowsError(try LisaFilesystemEditing.addingFile(invalid, named: "{D105T3}", to: targetImage))
        let targetContainer = try DiskImage(data: targetImage)
        let targetBytes = Binary(bytes: targetContainer.sectors)
        let base = Int(try targetBytes.u16(14))
        let mddf = base * 512
        let bitmap = (base + Int(try targetBytes.u32(mddf + 136))) * 512
        let slist = Int(try targetBytes.u32(mddf + 148))
        let packing = Int(try targetBytes.u16(mddf + 152))
        let targetCatalogID = try XCTUnwrap(try LisaVolume(data: targetImage).entries.first {
            $0.name == "{!CATALOG}"
        }?.fileID)
        let slot = (base + slist + targetCatalogID / packing) * 512 + targetCatalogID % packing * 14
        let hint = Int(try targetBytes.u32(slot))
        var damagedSectors = targetContainer.sectors
        damagedSectors[bitmap + hint / 8] &= ~(UInt8(1) << (hint % 8))
        let damagedImage = try targetContainer.replacingTaggedSectors(with: damagedSectors, tags: targetContainer.tags)
        XCTAssertThrowsError(try LisaFilesystemEditing.addingFile(snapshot, named: "{D105T3}", to: damagedImage))
        let stagedFile = try LisaFilesystemEditing.addingFile(snapshot, named: "{D105T3}", to: targetImage)
        let stagedRaw = try LisaVolume(data: stagedFile)
        let stagedEntry = try XCTUnwrap(stagedRaw.entries.first { $0.name == "{D105T3}" })
        XCTAssertEqual(try stagedRaw.data(for: stagedEntry), snapshot.contents)
        let stagedContainer = try DiskImage(data: stagedFile)
        let expectedContainer = try DiskImage(data: Data(contentsOf: URL(fileURLWithPath: directory)
            .appendingPathComponent("16-after copy target.dc42")))
        XCTAssertEqual(try Binary(bytes: stagedContainer.sectors).u32(28 * 512 + 186),
                       try Binary(bytes: expectedContainer.sectors).u32(28 * 512 + 186))

        func catalogData(_ volume: LisaVolume) throws -> Data {
            let entry = try XCTUnwrap(volume.entries.first { $0.name == "{!CATALOG}" })
            return try volume.data(for: entry)
        }
        let (targetBefore, _) = try load("14-before copy target.dc42")
        let targetObjects = try LisaDesktopCatalog.read(catalogData(targetBefore))
        let targetRoot = try XCTUnwrap(targetObjects.firstIndex { $0.id == 1 }) + 1
        let copiedImage = try LisaVolume.addingDesktopDocument(document, to: targetImage, parentEntryID: targetRoot)
        if let output = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_COPY_OUTPUT"] {
            try copiedImage.write(to: URL(fileURLWithPath: output), options: .withoutOverwriting)
        }
        let copiedVolume = try LisaVolume(data: copiedImage)
        let copiedDesktop = try XCTUnwrap(LisaDesktopVolume(volume: copiedVolume))
        let copiedDocument = try XCTUnwrap(copiedDesktop.entries.first { $0.name == "Third Calc" })
        XCTAssertEqual(try copiedDesktop.data(for: copiedDocument), try sourceDesktopBefore.data(for: original))
        let copiedObjects = try LisaDesktopCatalog.read(catalogData(copiedVolume))
        let copiedRoot = try XCTUnwrap(copiedObjects.firstIndex { $0.id == 1 }) + 1
        XCTAssertThrowsError(try LisaVolume.addingDesktopDocument(document, to: copiedImage, parentEntryID: copiedRoot))
        XCTAssertFalse(targetDesktopBefore.entries.contains { $0.name == "Third Calc" })
        let expected = try catalogData(targetAfter)
        let reader = Binary(bytes: expected)
        let root = Int(try reader.u32(34))
        let descriptor = root + Int(try reader.u16(20)) - 12
        let count = Int(try reader.u16(descriptor))
        var copiedRecord: Data?
        for index in 0..<count {
            let start = Int(try reader.u16(descriptor - 2 - index * 2))
            let end = Int(try reader.u16(descriptor - 4 - index * 2))
            let record = try reader.data(root + start, end - start)
            if try Binary(bytes: record).u32(8) == 105 { copiedRecord = record }
        }
        let (rebuilt, id) = try LisaDesktopCatalog.insertingDocument(try XCTUnwrap(copiedRecord),
                                                                      into: catalogData(targetBefore), parentID: 1)
        XCTAssertEqual(id, 105)
        let actualObjects = try LisaDesktopCatalog.read(rebuilt)
        let expectedObjects = try LisaDesktopCatalog.read(expected)
        XCTAssertEqual(actualObjects.map(\.name), expectedObjects.map(\.name))
        XCTAssertEqual(actualObjects.map(\.id), expectedObjects.map(\.id))
        XCTAssertEqual(try Binary(bytes: rebuilt).u16(4), try reader.u16(4))
        XCTAssertEqual(try Binary(bytes: rebuilt).u32(52), try reader.u32(52))
        let targetCatalog = try XCTUnwrap(targetBefore.entries.first { $0.name == "{!CATALOG}" })
        let staged = try targetBefore.replacingFileData(rebuilt, for: targetCatalog)
        let stagedVolume = try LisaVolume(data: staged)
        let stagedDesktop = try XCTUnwrap(LisaDesktopVolume(volume: stagedVolume))
        XCTAssertTrue(stagedDesktop.entries.contains { $0.name == "Third Calc" })
        XCTAssertFalse(targetDesktopBefore.entries.contains { $0.name == "Third Calc" })
    }

    func testFilesystemDeletionAgainstLisaEmSnapshotWhenEnabled() throws {
        guard let directory = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_DESKTOP_SAMPLES"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_DESKTOP_SAMPLES to the Lisa snapshot folder.")
        }
        let folder = URL(fileURLWithPath: directory)
        let original = try Data(contentsOf: folder.appendingPathComponent("04-trash.dc42"))
        let expected = try Data(contentsOf: folder.appendingPathComponent("05-delete.dc42"))
        let before = try LisaVolume(data: original)
        let deleted = try XCTUnwrap(before.entries.first { $0.name == "{D104T3}" })
        let result = try LisaFilesystemEditing.deletingFile(named: deleted.name, from: original)
        let after = try LisaVolume(data: result)
        XCTAssertFalse(after.entries.contains { $0.name == deleted.name })
        for entry in before.entries where entry.name != deleted.name && !entry.isDirectory {
            let retained = try XCTUnwrap(after.entries.first { $0.name == entry.name })
            XCTAssertEqual(try after.data(for: retained), try before.data(for: entry))
        }
        let actualImage = try DiskImage(data: result)
        let expectedImage = try DiskImage(data: expected)
        XCTAssertEqual(actualImage.sectors.subdata(in: (29 * 512)..<(30 * 512)),
                       expectedImage.sectors.subdata(in: (29 * 512)..<(30 * 512)))
        XCTAssertEqual(actualImage.sectors.subdata(in: (30 * 512 + 11 * 14)..<(30 * 512 + 12 * 14)),
                       expectedImage.sectors.subdata(in: (30 * 512 + 11 * 14)..<(30 * 512 + 12 * 14)))
        for offset in [158, 176, 186, 188] {
            XCTAssertEqual(try Binary(bytes: actualImage.sectors).u16(28 * 512 + offset),
                           try Binary(bytes: expectedImage.sectors).u16(28 * 512 + offset))
        }
        let container = try DiskImage(data: original)
        var damaged = container.sectors
        damaged[29 * 512 + 17 / 8] &= ~(UInt8(1) << (17 % 8))
        let badBitmap = try container.replacingTaggedSectors(with: damaged, tags: container.tags)
        XCTAssertThrowsError(try LisaFilesystemEditing.deletingFile(named: deleted.name, from: badBitmap))
        damaged = container.sectors
        damaged[45 * 512 + 72] = 1
        let protected = try container.replacingTaggedSectors(with: damaged, tags: container.tags)
        XCTAssertThrowsError(try LisaFilesystemEditing.deletingFile(named: deleted.name, from: protected))
        XCTAssertThrowsError(try LisaFilesystemEditing.deletingFile(named: deleted.name, from: result))
        XCTAssertNotNil(before.entries.first { $0.name == deleted.name })
    }

    func testDesktopDeletionRemovesCatalogAndBackingFilesAtomicallyWhenEnabled() throws {
        guard let directory = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_DESKTOP_SAMPLES"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_DESKTOP_SAMPLES to the Lisa snapshot folder.")
        }
        let folder = URL(fileURLWithPath: directory)
        for (filename, name, backing) in [
            ("04-trash.dc42", "Test one", "{D104T3}"),
            ("08-second-empty.dc42", "Second Calc", "")
        ] {
            let original = try Data(contentsOf: folder.appendingPathComponent(filename))
            let volume = try LisaVolume(data: original)
            let desktop = try XCTUnwrap(LisaDesktopVolume(volume: volume))
            let entry = try XCTUnwrap(desktop.entries.first { $0.name == name })
            let staged = try LisaVolume.deletingDesktopDocument(in: original, entryID: entry.id)
            if filename == "04-trash.dc42",
               let output = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_DELETE_OUTPUT"] {
                try staged.write(to: URL(fileURLWithPath: output), options: .withoutOverwriting)
            }
            let edited = try LisaVolume(data: staged)
            let editedDesktop = try XCTUnwrap(LisaDesktopVolume(volume: edited))
            XCTAssertFalse(editedDesktop.entries.contains { $0.name == name })
            if !backing.isEmpty {
                XCTAssertFalse(edited.entries.contains { $0.name == backing })
            }
            for other in volume.entries where !other.isDirectory && other.name != "{!CATALOG}" && other.name != backing {
                let retained = try XCTUnwrap(edited.entries.first { $0.name == other.name })
                XCTAssertEqual(try volume.data(for: other), try edited.data(for: retained))
            }
            XCTAssertTrue(desktop.entries.contains { $0.name == name })
            let disk = try XCTUnwrap(desktop.entries.first { $0.parentID == 0 })
            XCTAssertThrowsError(try LisaVolume.deletingDesktopDocument(in: original, entryID: disk.id))
        }
    }

    func testProvidedTwiggyDesktopWhenEnabled() throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_TWIGGY_DESKTOP_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_TWIGGY_DESKTOP_SAMPLE to the LisaDraw Twiggy image.")
        }
        let url = URL(fileURLWithPath: path)
        let original = try Data(contentsOf: url)
        let raw = try LisaVolume(data: original)
        let desktop = try XCTUnwrap(LisaDesktopVolume(volume: raw))
        let examples = try XCTUnwrap(desktop.entries.first { $0.name == "LisaDraw Examples" })
        let other = try XCTUnwrap(desktop.entries.first { $0.name == "Other Examples" })
        let dirt = try XCTUnwrap(desktop.entries.first { $0.name == "Dirt" })
        XCTAssertEqual(other.parentID, examples.id)
        XCTAssertEqual(dirt.parentID, other.id)
        let rawDirt = try XCTUnwrap(raw.entries.first { $0.name == "{D110T4}" })
        XCTAssertEqual(try desktop.data(for: dirt), try raw.data(for: rawDirt))
        let tool = try XCTUnwrap(desktop.entries.first { $0.name == "LisaDraw" })
        XCTAssertTrue(tool.isDirectory)
        XCTAssertEqual(Set(desktop.entries.filter { $0.parentID == tool.id }.map(\.name)),
                       ["{T4}MENUS.TEXT", "{T4}OBJ", "{T4}PHRASE"])
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testProvidedOS2DesktopWhenEnabled() throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_OS2_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_OS2_SAMPLE to a Lisa OS 2 image.")
        }
        let raw = try LisaVolume(data: Data(contentsOf: URL(fileURLWithPath: path)))
        let desktop = try XCTUnwrap(LisaDesktopVolume(volume: raw))
        XCTAssertTrue(desktop.entries.contains { $0.name == "Wastebasket" })
    }

    func testOS2FilesystemCopyAndDeleteWhenSamplesProvided() throws {
        guard let directory = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_OS2_SNAPSHOTS"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_OS2_SNAPSHOTS to the Lisa OS 2 snapshot folder.")
        }
        let folder = URL(fileURLWithPath: directory)
        let source = try Data(contentsOf: folder.appendingPathComponent("08-source.image"))
        let target = try Data(contentsOf: folder.appendingPathComponent("10-destination-snapshot.image"))
        let reference = try LisaVolume(data: Data(contentsOf: folder.appendingPathComponent("10-destination-after-copy.image")))
        let snapshot = try LisaFilesystemEditing.snapshotFile(named: "{D101T3}", from: source)
        let copied = try LisaFilesystemEditing.addingFile(snapshot, named: "{D101T3}", to: target)
        let result = try LisaVolume(data: copied)
        let file = try XCTUnwrap(result.entries.first { $0.name == "{D101T3}" })
        let referenceFile = try XCTUnwrap(reference.entries.first { $0.name == "{D101T3}" })
        XCTAssertEqual(try result.data(for: file), try reference.data(for: referenceFile))
        XCTAssertThrowsError(try LisaFilesystemEditing.addingFile(snapshot, named: "{D101T3}", to: copied))
        let deleted = try LisaFilesystemEditing.deletingFile(named: "{D101T3}", from: copied)
        XCTAssertFalse(try LisaVolume(data: deleted).entries.contains { $0.name == "{D101T3}" })
        let recopied = try LisaFilesystemEditing.addingFile(snapshot, named: "{D101T3}", to: deleted)
        let recopiedVolume = try LisaVolume(data: recopied)
        let recopiedFile = try XCTUnwrap(recopiedVolume.entries.first { $0.name == "{D101T3}" })
        XCTAssertEqual(try recopiedVolume.data(for: recopiedFile), snapshot.contents)
        let collision = try LisaFilesystemEditing.addingFile(snapshot, named: "{D107T3}", to: target)
        XCTAssertThrowsError(try LisaFilesystemEditing.addingFile(snapshot, named: "{D136T3}", to: collision))

        let damaged = try DiskImage(data: target)
        var sectors = damaged.sectors
        let bitmap = (28 + 1) * 512
        sectors[bitmap + 8 / 8] &= ~(UInt8(1) << (8 % 8))
        let damagedImage = try damaged.replacingTaggedSectors(with: sectors, tags: damaged.tags)
        XCTAssertThrowsError(try LisaFilesystemEditing.addingFile(snapshot, named: "{D101T3}", to: damagedImage))
        let damagedCopy = try DiskImage(data: copied)
        var damagedSectors = damagedCopy.sectors
        damagedSectors[bitmap + 8 / 8] &= ~(UInt8(1) << (8 % 8))
        let invalidCopy = try damagedCopy.replacingTaggedSectors(with: damagedSectors, tags: damagedCopy.tags)
        XCTAssertThrowsError(try LisaFilesystemEditing.deletingFile(named: "{D101T3}", from: invalidCopy))
    }

    func testOS2DesktopCopyAndDeleteWhenSamplesProvided() throws {
        guard let directory = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_OS2_SNAPSHOTS"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_OS2_SNAPSHOTS to the Lisa OS 2 snapshot folder.")
        }
        let folder = URL(fileURLWithPath: directory)
        let source = try Data(contentsOf: folder.appendingPathComponent("08-source.image"))
        let target = try Data(contentsOf: folder.appendingPathComponent("10-destination-snapshot.image"))
        let desktop = try XCTUnwrap(LisaDesktopVolume(volume: LisaVolume(data: source)))
        let entry = try XCTUnwrap(desktop.entries.first { $0.name == "source" })
        let snapshot = try LisaVolume.snapshotDesktopDocument(in: source, entryID: entry.id)
        let package = try PropertyListEncoder().encode(snapshot)
        let decoded = try PropertyListDecoder().decode(LisaDocumentSnapshot.self, from: package)
        let targetDesktop = try XCTUnwrap(LisaDesktopVolume(volume: LisaVolume(data: target)))
        let copy = try LisaVolume.addingDesktopDocument(decoded, to: target,
                                                        parentEntryID: XCTUnwrap(targetDesktop.diskEntryID))
        let copied = try XCTUnwrap(LisaDesktopVolume(volume: LisaVolume(data: copy)))
        let copiedEntry = try XCTUnwrap(copied.entries.first { $0.name == "source" })
        XCTAssertEqual(try copied.data(for: copiedEntry), try desktop.data(for: entry))
        XCTAssertThrowsError(try LisaVolume.addingDesktopDocument(decoded, to: copy,
                                                                  parentEntryID: XCTUnwrap(copied.diskEntryID)))
        let deleted = try LisaVolume.deletingDesktopDocument(in: copy, entryID: copiedEntry.id)
        let deletedVolume = try LisaVolume(data: deleted)
        XCTAssertFalse(try XCTUnwrap(LisaDesktopVolume(volume: deletedVolume)).entries.contains { $0.name == "source" })
        XCTAssertFalse(deletedVolume.entries.contains { $0.name == "{D101T3}" })
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("08-source.image")), source)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("10-destination-snapshot.image")), target)
        let trashed = try Data(contentsOf: folder.appendingPathComponent("06-trash.image"))
        let trashDesktop = try XCTUnwrap(LisaDesktopVolume(volume: LisaVolume(data: trashed)))
        let trashEntry = try XCTUnwrap(trashDesktop.entries.first { $0.name == "Renamed Calc" })
        let trashDeleted = try LisaVolume.deletingDesktopDocument(in: trashed, entryID: trashEntry.id)
        let trashVolume = try LisaVolume(data: trashDeleted)
        XCTAssertFalse(try XCTUnwrap(LisaDesktopVolume(volume: trashVolume)).entries.contains { $0.name == "Renamed Calc" })
        XCTAssertFalse(trashVolume.entries.contains { $0.name == "{D101T3}" })
        if let os3Directory = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_COPY_SAMPLES"] {
            let os3 = try Data(contentsOf: URL(fileURLWithPath: os3Directory)
                .appendingPathComponent("14-before copy target.dc42"))
            let os3Desktop = try XCTUnwrap(LisaDesktopVolume(volume: LisaVolume(data: os3)))
            XCTAssertThrowsError(try LisaVolume.addingDesktopDocument(decoded, to: os3,
                                                                     parentEntryID: XCTUnwrap(os3Desktop.diskEntryID)))
        }
    }

    func testProvidedOS2WritingSnapshotsWhenEnabled() throws {
        guard let directory = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_OS2_SNAPSHOTS"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_OS2_SNAPSHOTS to the Lisa OS 2 snapshot folder.")
        }
        let folder = URL(fileURLWithPath: directory)
        func load(_ name: String) throws -> LisaDesktopVolume {
            let raw = try LisaVolume(data: Data(contentsOf: folder.appendingPathComponent("\(name).image")))
            XCTAssertEqual(raw.version, 2)
            return try XCTUnwrap(LisaDesktopVolume(volume: raw))
        }
        let baseline = try load("00-baseline")
        let empty = try load("02-empty")
        let saved = try load("03-saved")
        let renamed = try load("05-renamed")
        let trashed = try load("06-trash")
        let deleted = try load("07-deleted")
        let source = try load("08-source")
        let destination = try load("09-destination")
        XCTAssertFalse(baseline.entries.contains { $0.name == "Untitled" })
        let emptyDocument = try XCTUnwrap(empty.entries.first { $0.name == "Untitled" })
        let savedDocument = try XCTUnwrap(saved.entries.first { $0.name == "Untitled" })
        XCTAssertTrue(emptyDocument.isExtractable)
        XCTAssertNotEqual(try empty.data(for: emptyDocument), try saved.data(for: savedDocument))
        let renamedDocument = try XCTUnwrap(renamed.entries.first { $0.name == "Renamed Calc" })
        XCTAssertEqual(renamedDocument.parentID, renamed.diskEntryID)
        let trashedDocument = try XCTUnwrap(trashed.entries.first { $0.name == "Renamed Calc" })
        let wastebasket = try XCTUnwrap(trashed.entries.first { $0.name == "Wastebasket" })
        XCTAssertEqual(trashedDocument.parentID, wastebasket.id)
        XCTAssertFalse(deleted.entries.contains { $0.name == "Renamed Calc" })
        let sourceDocument = try XCTUnwrap(source.entries.first { $0.name == "source" })
        let copiedDocument = try XCTUnwrap(destination.entries.first { $0.name == "source" })
        XCTAssertEqual(try source.data(for: sourceDocument), try destination.data(for: copiedDocument))
        let disk = try XCTUnwrap(destination.entries.first { $0.id == destination.diskEntryID })
        XCTAssertEqual(disk.name, "Micro diskette")

        func catalog(_ name: String) throws -> Data {
            let raw = try LisaVolume(data: Data(contentsOf: folder.appendingPathComponent("\(name).image")))
            let entry = try XCTUnwrap(raw.entries.first { $0.name == "{!CATALOG}" })
            return try raw.data(for: entry)
        }
        let sourceCatalog = try catalog("08-source")
        let sourceObject = try XCTUnwrap(LisaDesktopCatalog.read(sourceCatalog).first { $0.name == "source" })
        let record = try LisaDesktopCatalog.documentRecord(id: Int32(sourceObject.id), from: sourceCatalog)
        let (inserted, id) = try LisaDesktopCatalog.insertingDocument(record, into: catalog("00-baseline"), parentID: 1)
        XCTAssertTrue(try LisaDesktopCatalog.read(inserted).contains { $0.name == "source" && $0.id == id })
        let removed = try LisaDesktopCatalog.deletingDocument(id: id, from: inserted)
        XCTAssertFalse(try LisaDesktopCatalog.read(removed).contains { $0.name == "source" })

        let beforeCopy = try load("10-destination-snapshot")
        let afterCopy = try load("10-destination-after-copy")
        let afterDiskRename = try load("10-destination-after-copy-and-rename")
        XCTAssertFalse(beforeCopy.entries.contains { $0.name == "source" })
        let copied = try XCTUnwrap(afterCopy.entries.first { $0.name == "source" })
        XCTAssertEqual(try source.data(for: sourceDocument), try afterCopy.data(for: copied))
        let renamedDisk = try XCTUnwrap(afterDiskRename.entries.first { $0.id == afterDiskRename.diskEntryID })
        XCTAssertEqual(renamedDisk.name, "Micro Diskette")
        let referenceCopy = try XCTUnwrap(LisaDesktopCatalog.read(catalog("10-destination-after-copy"))
            .first { $0.name == "source" })
        XCTAssertEqual(id, Int32(referenceCopy.id))
    }

    func testProvidedOfficeApplicationKindsWhenEnabled() throws {
        guard let directory = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_APP_DIR"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_APP_DIR to the Lisa application images.")
        }
        let applications = [
            ("LisaWrite D1.image", "LisaWrite"),
            ("LisaGraph.image", "LisaGraph"),
            ("LisaCalc.image", "LisaCalc"),
            ("LisaDraw.image", "LisaDraw"),
            ("LisaList.image", "LisaList"),
            ("LisaProject.image", "LisaProject"),
            ("LisaTerminal.image", "LisaTerminal")
        ]
        for (filename, application) in applications {
            let url = URL(fileURLWithPath: directory).appendingPathComponent(filename)
            let raw = try LisaVolume(data: Data(contentsOf: url))
            let desktop = try XCTUnwrap(LisaDesktopVolume(volume: raw), filename)
            let paper = try XCTUnwrap(desktop.entries.first { $0.name == "\(application) Paper" }, filename)
            XCTAssertFalse(paper.isExtractable, filename)
            XCTAssertEqual(paper.typeDescription, "\(application) stationery", filename)
        }
    }

    func testProvidedTwiggyCatalogsWhenEnabled() throws {
        guard let directory = ProcessInfo.processInfo.environment["MACFLOPPY_TWIGGY_DIR"] else {
            throw XCTSkip("Set MACFLOPPY_TWIGGY_DIR to the supplied Twiggy images.")
        }
        let names = [
            "PascalWorkshop1.0_1of3_682-0016-A.dc42",
            "PascalWorkshop1.0_2of3_682-0050-A.dc42",
            "PascalWorkshop1.0_3of3_682-0051-B.dc42",
            "t025_Lisa_Guide.dc42", "t021_Lisa_Draw.dc42",
            "t001_Office_System_I.dc42", "LisaTerminal_1_Scott_Lewis.dc42"
        ]
        for name in names {
            let url = URL(fileURLWithPath: directory).appendingPathComponent(name)
            let raw = try LisaVolume(data: Data(contentsOf: url))
            let desktop = try LisaDesktopVolume(volume: raw)
            if raw.entries.contains(where: { $0.name.caseInsensitiveCompare("{!CATALOG}") == .orderedSame }) {
                XCTAssertNotNil(desktop, name)
            } else {
                XCTAssertNil(desktop, name)
            }
        }
    }
}
