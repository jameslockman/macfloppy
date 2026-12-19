import AppKit
import XCTest
import HFSCore
@testable import MacFloppyApp

final class PascalClipboardTests: XCTestCase {
    @MainActor
    func testNewImageFlowCreatesBlankPascalImages() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        for (format, capacity) in [(6, PascalFloppyCapacity.singleSided400K), (7, .doubleSided800K)] {
            let destination = directory.appendingPathComponent("Pascal \(capacity.rawValue).img")
            let model = Model()
            model.showReadOnlyWarnings = { _ in }
            model.createImage(at: destination, name: "PASCAL", format: format)

            for _ in 0..<500 where model.busy {
                try await Task.sleep(for: .milliseconds(10))
            }

            XCTAssertFalse(model.busy)
            XCTAssertNil(model.error)
            XCTAssertEqual(try Data(contentsOf: destination).count, capacity.rawValue)
            let volume = try XCTUnwrap(model.readOnlyVolume as? PascalVolume)
            XCTAssertEqual(volume.name, "PASCAL")
            XCTAssertTrue(volume.entries.isEmpty)
        }
    }

    @MainActor
    func testPascalCopyPasteAndImageDragDrop() async throws {
        _ = NSApplication.shared
        let pascalImage = makePascalImage()
        let pascalURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).img")
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).img")
        defer {
            try? FileManager.default.removeItem(at: pascalURL)
            try? FileManager.default.removeItem(at: output)
        }

        let pascal = Model()
        pascal.openImage(at: pascalURL, capturedImage: pascalImage)
        try await waitForIdle(pascal)
        XCTAssertTrue(pascal.canInsertFiles)
        XCTAssertTrue(pascal.canSaveAs)

        let clipboard = NSPasteboard(name: NSPasteboard.Name(UUID().uuidString))
        defer { clipboard.releaseGlobally() }
        let hfsSourceBlank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Source"))
        let hfsSource = try HFSVolume(data: hfsSourceBlank.addingFiles([
            HFSFileToImport(name: "FROM-HFS", dataFork: Data("from HFS".utf8))
        ]))
        let hfsEntry = try XCTUnwrap(hfsSource.entries.first { $0.name == "FROM-HFS" })
        let source = Model()
        source.volume = hfsSource
        source.selectedIDs = [hfsEntry.id]
        source.copySelection(to: clipboard)
        pascal.pasteItems(from: clipboard)
        try await waitForIdle(pascal)

        let added = try XCTUnwrap((pascal.readOnlyVolume as? PascalVolume)?.entries.first { $0.name == "FROM-HFS" })
        XCTAssertEqual(try (pascal.readOnlyVolume as! PascalVolume).data(for: added), Data("from HFS".utf8))

        let dropSourceBlank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Drop"))
        let dropSource = try HFSVolume(data: dropSourceBlank.addingFiles([
            HFSFileToImport(name: "DRAGGED", dataFork: Data("dragged".utf8))
        ]))
        let dropEntry = try XCTUnwrap(dropSource.entries.first { $0.name == "DRAGGED" })
        let dropModel = Model()
        dropModel.volume = dropSource
        let dragPayload = ImageDragPayload(documentID: dropModel.documentID, itemID: dropEntry.id,
                                           copiedItem: try dropSource.copiedItems(ids: [dropEntry.id]).first,
                                           ancestorIDs: [])
        let dragPasteboard = NSPasteboard(name: NSPasteboard.Name(UUID().uuidString))
        defer { dragPasteboard.releaseGlobally() }
        dragPasteboard.clearContents()
        XCTAssertTrue(dragPasteboard.setData(try JSONEncoder().encode(dragPayload),
                                             forType: NSPasteboard.PasteboardType(ImageDragPayload.type)))
        XCTAssertEqual(pascal.imageDragOperation(for: dragPasteboard), .copy)
        XCTAssertTrue(pascal.receivePasteboard(dragPasteboard, into: 2))
        try await waitForIdle(pascal)
        let updatedPascal = try XCTUnwrap(pascal.readOnlyVolume as? PascalVolume)
        let dragged = try XCTUnwrap(updatedPascal.entries.first { $0.name == "DRAGGED" })
        XCTAssertEqual(try updatedPascal.data(for: dragged), Data("dragged".utf8))

        let finderFile = FileManager.default.temporaryDirectory.appendingPathComponent("FINDER-DROP")
        defer { try? FileManager.default.removeItem(at: finderFile) }
        try Data("from Finder".utf8).write(to: finderFile)
        let finderPasteboard = NSPasteboard(name: NSPasteboard.Name(UUID().uuidString))
        defer { finderPasteboard.releaseGlobally() }
        finderPasteboard.clearContents()
        XCTAssertTrue(finderPasteboard.writeObjects([finderFile as NSURL]))
        XCTAssertTrue(pascal.receivePasteboard(finderPasteboard, into: 2))
        try await waitForIdle(pascal)
        let finalPascal = try XCTUnwrap(pascal.readOnlyVolume as? PascalVolume)
        let finderEntry = try XCTUnwrap(finalPascal.entries.first { $0.name == "FINDER-DROP" })
        XCTAssertEqual(try finalPascal.data(for: finderEntry), Data("from Finder".utf8))

        let target = Model()
        target.volume = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Target"))
        pascal.selectedReadOnlyIDs = [added.id]
        pascal.copySelection(to: clipboard)
        target.pasteItems(from: clipboard)
        try await waitForIdle(target)
        let targetEntry = try XCTUnwrap(target.volume?.entries.first { $0.name == "FROM-HFS" })
        let targetVolume = try XCTUnwrap(target.volume)
        XCTAssertEqual(try targetVolume.data(for: targetEntry), Data("from HFS".utf8))

        let outline = NSOutlineView()
        let coordinator = ReadOnlyOutline.Coordinator(model: pascal)
        coordinator.outline = outline
        outline.delegate = coordinator
        outline.dataSource = coordinator
        outline.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name")))
        coordinator.update(volume: finalPascal)
        let node = try XCTUnwrap(coordinator.nodes[added.id])
        let promise = try XCTUnwrap(coordinator.outlineView(outline, pasteboardWriterForItem: node)
            as? ReadOnlyImageFilePromise)
        let dragType = NSPasteboard.PasteboardType(ImageDragPayload.type)
        let payload = try XCTUnwrap(promise.pasteboardPropertyList(forType: dragType) as? Data)
        let pascalDragPasteboard = NSPasteboard(name: NSPasteboard.Name(UUID().uuidString))
        defer { pascalDragPasteboard.releaseGlobally() }
        pascalDragPasteboard.clearContents()
        XCTAssertTrue(pascalDragPasteboard.setData(payload, forType: dragType))
        XCTAssertEqual(target.imageDragOperation(for: pascalDragPasteboard), .copy)
        XCTAssertTrue(target.receivePasteboard(pascalDragPasteboard, into: 2))
        try await waitForIdle(target)
        let targetAfterDrop = try XCTUnwrap(target.volume)
        let copiedEntry = try XCTUnwrap(targetAfterDrop.entries.first { $0.name == "FROM-HFS copy" })
        XCTAssertEqual(try targetAfterDrop.data(for: copiedEntry), Data("from HFS".utf8))

        pascal.saveImage(asCopy: true, to: output)
        try await waitForIdle(pascal)
        let saved = try PascalVolume(data: Data(contentsOf: output))
        XCTAssertTrue(saved.entries.contains { $0.name == "FROM-HFS" })
        XCTAssertTrue(saved.entries.contains { $0.name == "DRAGGED" })
    }

    @MainActor
    private func waitForIdle(_ model: Model) async throws {
        for _ in 0..<500 where model.busy {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.error)
    }

    private func makePascalImage() -> Data {
        var data = Data(repeating: 0, count: 800 * 512)
        func put(_ value: Int, at offset: Int) {
            data[offset] = UInt8((value >> 8) & 255)
            data[offset + 1] = UInt8(value & 255)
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
        put(1, at: directory + 16)
        let entry = directory + 26
        put(6, at: entry)
        put(7, at: entry + 2)
        name("BOOT", at: entry + 6)
        put(5, at: entry + 22)
        data.replaceSubrange((6 * 512)..<(6 * 512 + 5), with: Data("boot!".utf8))
        return data
    }
}
