import AppKit
import XCTest
import HFSCore
@testable import MacFloppyApp

final class DragInteractionTests: XCTestCase {
    @MainActor
    func testFinderOpenRequestsQueueAndCreateDistinctWindows() throws {
        _ = NSApplication.shared
        let delegate = ApplicationDelegate()
        let first = URL(fileURLWithPath: "/tmp/First.img")
        let second = URL(fileURLWithPath: "/tmp/Second.image")
        delegate.application(NSApplication.shared, open: [first, second])
        var requests: [ImageWindowRequest] = []
        delegate.installOpenHandler { requests.append($0) }
        XCTAssertEqual(requests.map(\.url), [first, second])
        XCTAssertNotEqual(requests[0].id, requests[1].id)
        let decoded = try JSONDecoder().decode(ImageWindowRequest.self, from: JSONEncoder().encode(requests[0]))
        XCTAssertEqual(decoded, requests[0])
        delegate.application(NSApplication.shared, open: [first])
        XCTAssertEqual(requests.count, 3)
        XCTAssertNotEqual(requests[0].id, requests[2].id)
    }

    @MainActor
    func testOpeningMultipleImagesKeepsStateAndErrorsIndependent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Open-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { XCTFail("Open test cleanup failed: \(error)") }
        }
        let firstURL = directory.appendingPathComponent("First.img")
        let secondURL = directory.appendingPathComponent("Second.image")
        try HFSVolume.blankFloppyImage(name: "First").write(to: firstURL)
        try HFSVolume.blankFloppyImage(name: "Second", capacity: .doubleDensity800K).write(to: secondURL)
        let first = Model()
        let second = Model()
        let invalid = Model()
        first.openImage(at: firstURL)
        second.openImage(at: secondURL)
        invalid.openImage(at: directory.appendingPathComponent("Missing.img"))
        while first.busy || second.busy || invalid.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(first.volume?.volumeName, "First")
        XCTAssertEqual(first.source, firstURL)
        XCTAssertEqual(second.volume?.volumeName, "Second")
        XCTAssertEqual(second.source, secondURL)
        XCTAssertNil(first.error)
        XCTAssertNil(second.error)
        XCTAssertNotNil(invalid.error)
        XCTAssertNil(invalid.volume)
        XCTAssertNotEqual(first.documentID, second.documentID)
    }

    @MainActor
    func testOpeningUnrepairableCatalogReportsFailureWithoutChangingSource() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Repair-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { XCTFail("Repair test cleanup failed: \(error)") }
        }
        let url = directory.appendingPathComponent("Damaged.img")
        var image = try HFSVolume.blankFloppyImage(name: "Test")
        func u16(_ offset: Int) -> Int { Int(image[offset]) * 256 + Int(image[offset + 1]) }
        let catalog = u16(1052) * 512 + u16(1174) * 512
        let leaf = catalog + 512
        image[leaf + 510] = 0xff
        image[leaf + 511] = 0xff
        image[leaf + 14] = 0xff
        try image.write(to: url)
        let model = Model()
        model.openImage(at: url)
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.error?.contains("Offset repair refused") == true)
        XCTAssertTrue(model.error?.contains("An emulator may mount the disk without checking every catalog record") == true)
        XCTAssertTrue(model.error?.contains("The original is unchanged") == true)
        XCTAssertNil(model.volume)
        XCTAssertEqual(try Data(contentsOf: url), image)
    }

    @MainActor
    func testOpeningRepairableCatalogRequiresConsentAndSaveAs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Repair-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { XCTFail("Repair test cleanup failed: \(error)") }
        }
        let url = directory.appendingPathComponent("Damaged.img")
        var image = try HFSVolume.blankFloppyImage(name: "Test")
        func u16(_ offset: Int) -> Int { Int(image[offset]) * 256 + Int(image[offset + 1]) }
        let leaf = u16(1052) * 512 + u16(1174) * 512 + 512
        image[leaf + 510] = 0xff
        image[leaf + 511] = 0xff
        try image.write(to: url)
        let cancelled = Model()
        cancelled.confirmCatalogRepair = { false }
        cancelled.openImage(at: url)
        while cancelled.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(cancelled.volume)
        XCTAssertNil(cancelled.error)
        let accepted = Model()
        accepted.confirmCatalogRepair = { true }
        accepted.openImage(at: url)
        while accepted.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(accepted.volume)
        XCTAssertNil(accepted.error)
        XCTAssertTrue(accepted.hasUnsavedChanges)
        XCTAssertFalse(accepted.canSave)
        accepted.saveImage()
        XCTAssertTrue(accepted.error?.contains("Save As") == true)
        XCTAssertEqual(try Data(contentsOf: url), image)
    }

    @MainActor
    func testCommandDeleteRoutesToFocusedOutlineOnly() throws {
        _ = NSApplication.shared
        let model = Model()
        model.volume = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Test"))
        let outline = ImageOutlineView()
        var deletionRequests = 0
        let coordinator = ImageOutline.Coordinator(model: model)
        outline.actionCoordinator = coordinator
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView?.addSubview(outline)
        outline.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name")))
        XCTAssertTrue(window.makeFirstResponder(outline))
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}",
            isARepeat: false, keyCode: 51))
        model.selectedIDs = [16, 17]
        XCTAssertTrue(window.firstResponder === outline, "\(String(describing: window.firstResponder))")
        XCTAssertTrue(model.canInsertFiles)
        XCTAssertNotNil(outline.actionCoordinator)
        XCTAssertEqual(event.keyCode, 51)
        XCTAssertEqual(event.modifierFlags.intersection(.deviceIndependentFlagsMask), .command)
        XCTAssertTrue(outline.handleCommandDelete(event) { deletionRequests += 1 })
        XCTAssertEqual(deletionRequests, 1)
        model.busy = true
        XCTAssertFalse(outline.handleCommandDelete(event) { deletionRequests += 1 })
        XCTAssertEqual(deletionRequests, 1)
        model.busy = false
        model.selectedIDs = []
        XCTAssertFalse(outline.handleCommandDelete(event) { deletionRequests += 1 })
        XCTAssertEqual(deletionRequests, 1)
    }

    @MainActor
    func testImageThumbnailsDetectContentsAndStayBoundedWithoutChangingForks() throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 160, pixelsHigh: 80,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let blank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Test"))
        let volume = try HFSVolume(data: blank.addingFiles([
            HFSFileToImport(name: "No extension", dataFork: png, resourceFork: Data([1, 2])),
            HFSFileToImport(name: "Not an image.png", dataFork: Data("plain text".utf8))
        ]))
        let before = volume.sectorData
        let catalog = ImageIconCatalog(volume: volume)
        let imageFile = try XCTUnwrap(volume.entries.first { $0.name == "No extension" })
        let textFile = try XCTUnwrap(volume.entries.first { $0.name == "Not an image.png" })
        let preview = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(catalog.icons[imageFile.id])))
        XCTAssertEqual(preview.pixelsWide, 64)
        XCTAssertEqual(preview.pixelsHigh, 32)
        XCTAssertTrue(catalog.thumbnailIDs.contains(imageFile.id))
        XCTAssertNil(catalog.icons[textFile.id])
        XCTAssertEqual(volume.sectorData, before)
        XCTAssertEqual(try volume.data(for: imageFile), png)
        XCTAssertEqual(try volume.data(for: imageFile, fork: .resource), Data([1, 2]))
    }

    @MainActor
    func testNativeCrossWindowFolderDropCopiesSnapshotAndDeduplicatesDescendants() async throws {
        _ = NSApplication.shared
        let blank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Source"))
        let folder = try HFSVolume(data: blank.addingFolder(name: "Folder"))
        let sourceVolume = try HFSVolume(data: folder.addingFiles([
            HFSFileToImport(name: "Document", dataFork: Data([1, 2]), resourceFork: Data([3, 4]))
        ], to: 16))
        let source = Model()
        source.volume = sourceVolume
        let coordinator = ImageOutline.Coordinator(model: source)
        let outline = ImageOutlineView()
        coordinator.outline = outline
        coordinator.update(volume: sourceVolume)
        let writers = try [16, 17].map { id in
            try XCTUnwrap(coordinator.outlineView(outline, pasteboardWriterForItem:
                XCTUnwrap(coordinator.nodes[UInt32(id)])))
        }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("MacFloppy-CrossDrag-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(pasteboard.writeObjects(writers))
        let destination = Model()
        destination.volume = try HFSVolume(data: blank.addingFolder(name: "Target"))
        XCTAssertEqual(destination.imageDragOperation(for: pasteboard), .copy)
        XCTAssertEqual(source.imageDragOperation(for: pasteboard), .move)
        XCTAssertTrue(destination.receivePasteboard(pasteboard, into: 16))
        while destination.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(destination.error)
        let copiedFolder = try XCTUnwrap(destination.volume?.entries.first { $0.name == "Folder" })
        let copiedFile = try XCTUnwrap(destination.volume?.entries.first { $0.name == "Document" })
        XCTAssertEqual(copiedFolder.parentID, 16)
        XCTAssertEqual(copiedFile.parentID, copiedFolder.id)
        XCTAssertEqual(destination.volume?.entries.filter { $0.name == "Document" }.count, 1)
        XCTAssertEqual(try destination.volume?.data(for: copiedFile), Data([1, 2]))
        XCTAssertEqual(try destination.volume?.data(for: copiedFile, fork: .resource), Data([3, 4]))
        XCTAssertEqual(source.volume?.sectorData, sourceVolume.sectorData)
        XCTAssertFalse(source.hasUnsavedChanges)
        XCTAssertTrue(destination.hasUnsavedChanges)
    }

    @MainActor
    func testSwiftUICrossWindowDropCopiesFilesToRootAtomically() async throws {
        let blank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Test"))
        let source = try HFSVolume(data: blank.addingFiles([
            HFSFileToImport(name: "One", dataFork: Data([1]), resourceFork: Data([2])),
            HFSFileToImport(name: "Two", dataFork: Data([3]))
        ]))
        let identity = UUID()
        let snapshots = try source.copiedItems(ids: [16, 17])
        let providers = try snapshots.enumerated().map { index, snapshot in
            let data = try JSONEncoder().encode(ImageDragPayload(documentID: identity, itemID: UInt32(16 + index),
                                                                 copiedItem: snapshot))
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: ImageDragPayload.type, visibility: .all) { completion in
                completion(data, nil)
                return nil
            }
            return provider
        }
        let destination = Model()
        destination.volume = blank
        XCTAssertTrue(destination.receiveDrop(providers, into: 2))
        while destination.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(destination.error)
        XCTAssertEqual(destination.volume?.entries.filter { !$0.isDirectory }.count, 2)
        let copied = try XCTUnwrap(destination.volume?.entries.first { $0.name == "One" })
        XCTAssertEqual(try destination.volume?.data(for: copied, fork: .resource), Data([2]))

        let before = try XCTUnwrap(destination.volume?.sectorData)
        destination.hasUnsavedChanges = false
        XCTAssertTrue(destination.receiveDrop(providers, into: 999))
        while destination.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(destination.error)
        XCTAssertEqual(destination.volume?.sectorData, before)
        XCTAssertFalse(destination.hasUnsavedChanges)
    }

    @MainActor
    func testCopyBetweenIndependentWindowsPreservesForksAndSource() async throws {
        _ = NSApplication.shared
        let sourceBlank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Source"))
        let sourceVolume = try HFSVolume(data: sourceBlank.addingFiles([
            HFSFileToImport(name: "Document", dataFork: Data([1, 2]), resourceFork: Data([3, 4]))
        ]))
        let destinationBlank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Destination"))
        let destinationVolume = try HFSVolume(data: destinationBlank.addingFolder(name: "Target"))
        let source = Model()
        let destination = Model()
        source.volume = sourceVolume
        destination.volume = destinationVolume
        source.selection = 16
        destination.selection = 16
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("MacFloppy-CrossWindow-\(UUID())"))
        defer { pasteboard.releaseGlobally() }

        source.copySelection(to: pasteboard)
        destination.pasteItems(from: pasteboard)
        while destination.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(source.error)
        XCTAssertNil(destination.error)
        let copied = try XCTUnwrap(destination.volume?.entries.first { $0.name == "Document" })
        XCTAssertEqual(copied.parentID, 16)
        XCTAssertEqual(try destination.volume?.data(for: copied, fork: .data), Data([1, 2]))
        XCTAssertEqual(try destination.volume?.data(for: copied, fork: .resource), Data([3, 4]))
        XCTAssertEqual(source.volume?.sectorData, sourceVolume.sectorData)
        XCTAssertFalse(source.hasUnsavedChanges)
        XCTAssertTrue(destination.hasUnsavedChanges)
    }

    @MainActor
    func testWindowLifecyclePreservesExistingDelegate() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let previous = CloseVeto()
        window.delegate = previous
        let lifecycle = LifecycleView(model: Model(), appDelegate: ApplicationDelegate())
        window.contentView?.addSubview(lifecycle)
        let delegate = window.delegate as? WindowCloseDelegate
        XCTAssertNotNil(delegate)
        XCTAssertFalse(delegate?.windowShouldClose(window) ?? true)
        XCTAssertTrue(previous.called)
        lifecycle.detach()
        XCTAssertTrue(window.delegate === previous)
    }

    @MainActor
    func testMultipleSelectionMenuAndAtomicDeletion() async throws {
        _ = NSApplication.shared
        let blank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Test"))
        let volume = try HFSVolume(data: blank.addingFiles([
            HFSFileToImport(name: "One", dataFork: Data([1])),
            HFSFileToImport(name: "Two", dataFork: Data([2])),
            HFSFileToImport(name: "Locked", dataFork: Data([3]), locked: true)
        ]))
        let model = Model()
        model.volume = volume
        let outline = ImageOutlineView()
        outline.allowsMultipleSelection = true
        let coordinator = ImageOutline.Coordinator(model: model)
        coordinator.outline = outline
        outline.delegate = coordinator
        outline.dataSource = coordinator
        outline.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name")))
        coordinator.update(volume: volume)
        let rows = IndexSet([outline.row(forItem: try XCTUnwrap(coordinator.nodes[16])),
                             outline.row(forItem: try XCTUnwrap(coordinator.nodes[17]))])
        outline.selectRowIndexes(rows, byExtendingSelection: false)
        let menu = coordinator.menu(for: outline.row(forItem: try XCTUnwrap(coordinator.nodes[16])))
        XCTAssertEqual(model.selectedIDs, [16, 17])
        XCTAssertTrue(try XCTUnwrap(menu.item(withTitle: "Delete...")).isEnabled)
        XCTAssertFalse(try XCTUnwrap(menu.item(withTitle: "Rename...")).isEnabled)
        model.deleteItems([16, 18])
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.volume?.sectorData, volume.sectorData)
        XCTAssertFalse(model.hasUnsavedChanges)
        model.error = nil
        model.deleteItems([16, 17])
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        XCTAssertThrowsError(try model.volume?.entry(id: 16))
        XCTAssertThrowsError(try model.volume?.entry(id: 17))
        XCTAssertEqual(try model.volume?.data(for: XCTUnwrap(model.volume?.entry(id: 18))), Data([3]))
        XCTAssertTrue(model.selectedIDs.isEmpty)
        XCTAssertTrue(model.hasUnsavedChanges)
    }

    @MainActor
    private final class CloseVeto: NSObject, NSWindowDelegate {
        var called = false
        func windowShouldClose(_ sender: NSWindow) -> Bool {
            called = true
            return false
        }
    }

    @MainActor
    func testOptionClickTogglesRowsAndPreservesMultipleSelection() throws {
        _ = NSApplication.shared
        let blank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Test"))
        let volume = try HFSVolume(data: blank.addingFiles([
            HFSFileToImport(name: "One", dataFork: Data()),
            HFSFileToImport(name: "Two", dataFork: Data()),
            HFSFileToImport(name: "Three", dataFork: Data())
        ]))
        let model = Model()
        model.volume = volume
        let outline = ImageOutlineView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView?.addSubview(outline)
        outline.allowsMultipleSelection = true
        outline.allowsEmptySelection = true
        let coordinator = ImageOutline.Coordinator(model: model)
        coordinator.outline = outline
        outline.delegate = coordinator
        outline.dataSource = coordinator
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        coordinator.update(volume: volume)
        XCTAssertEqual(outline.numberOfRows, 3)
        outline.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let point = outline.rect(ofRow: 2)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown,
                                                     location: outline.convert(NSPoint(x: point.midX, y: point.midY), to: nil),
                                                     modifierFlags: [.option], timestamp: 0,
                                                     windowNumber: window.windowNumber, context: nil,
                                                     eventNumber: 0, clickCount: 1, pressure: 1))
        outline.mouseDown(with: event)
        XCTAssertEqual(outline.selectedRowIndexes, IndexSet([0, 2]))
        XCTAssertEqual(model.selectedIDs.count, 2)
        coordinator.update(volume: volume)
        XCTAssertEqual(outline.selectedRowIndexes, IndexSet([0, 2]))
        outline.mouseDown(with: event)
        XCTAssertEqual(outline.selectedRowIndexes, IndexSet(integer: 0))
    }

    @MainActor
    func testCopyAndPasteMultipleSelectedItemsFromSnapshot() async throws {
        _ = NSApplication.shared
        let blank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Test"))
        let folder = try HFSVolume(data: blank.addingFolder(name: "Target"))
        let volume = try HFSVolume(data: folder.addingFiles([
            HFSFileToImport(name: "One", dataFork: Data([1]), resourceFork: Data([3])),
            HFSFileToImport(name: "Two", dataFork: Data([2]))
        ]))
        let model = Model()
        model.volume = volume
        model.selection = 17
        model.selectedIDs = [17, 18]
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("MacFloppy-Copy-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        model.copySelection(to: pasteboard)
        XCTAssertNil(model.error)
        model.pasteItems(from: pasteboard, into: 16)
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        let one = try XCTUnwrap(model.volume?.entries.first { $0.name == "One" && $0.parentID == 16 })
        XCTAssertEqual(try model.volume?.data(for: one, fork: .resource), Data([3]))
        XCTAssertNotNil(model.volume?.entries.first { $0.name == "Two" && $0.parentID == 16 })
        XCTAssertTrue(model.hasUnsavedChanges)
        XCTAssertEqual(volume.entries.count, 4)
    }

    @MainActor
    func testPasteFinderFileIntoSelectedFolder() async throws {
        _ = NSApplication.shared
        let blank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Test"))
        let model = Model()
        model.volume = try HFSVolume(data: blank.addingFolder(name: "Target"))
        model.selection = 16
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Paste-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: root) }
            catch { XCTFail("Paste test cleanup failed: \(error)") }
        }
        let file = root.appendingPathComponent("Document")
        try Data([1, 2]).write(to: file)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("MacFloppy-Paste-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(pasteboard.writeObjects([file as NSURL]))
        model.pasteItems(from: pasteboard)
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        let entry = try XCTUnwrap(model.volume?.entries.first { $0.name == "Document" })
        XCTAssertEqual(entry.parentID, 16)
        XCTAssertEqual(try model.volume?.data(for: entry), Data([1, 2]))
    }

    @MainActor
    func testMultipleMoveRefusesPartialChangesOnCollision() async throws {
        _ = NSApplication.shared
        let blank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Test"))
        let folder = try HFSVolume(data: blank.addingFolder(name: "Target"))
        let source = try HFSVolume(data: folder.addingFiles([
            HFSFileToImport(name: "One", dataFork: Data()), HFSFileToImport(name: "Two", dataFork: Data())
        ]))
        let volume = try HFSVolume(data: source.addingFiles([HFSFileToImport(name: "Two", dataFork: Data())], to: 16))
        let model = Model()
        model.volume = volume
        model.moveItems([17, 18], to: 16)
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.volume?.sectorData, volume.sectorData)
        XCTAssertFalse(model.hasUnsavedChanges)
    }

    @MainActor
    func testItemMenuAndNativeFolderDrop() async throws {
        _ = NSApplication.shared
        let empty = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Test"))
        let withFolder = try HFSVolume(data: empty.addingFolder(name: "Folder"))
        let volume = try HFSVolume(data: withFolder.addingFiles([
            HFSFileToImport(name: "Document", dataFork: Data("content".utf8))
        ]))
        let model = Model()
        model.volume = volume
        let outline = ImageOutlineView()
        let coordinator = ImageOutline.Coordinator(model: model)
        coordinator.outline = outline
        outline.delegate = coordinator
        outline.dataSource = coordinator
        outline.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name")))
        coordinator.update(volume: volume)
        let folder = try XCTUnwrap(coordinator.nodes[16])
        let menu = coordinator.menu(for: outline.row(forItem: folder))
        XCTAssertEqual(menu.items.map(\.title), ["New folder...", "Copy", "Paste", "Rename...", "Move to folder...", "Delete..."])
        XCTAssertTrue(menu.items.allSatisfy(\.isEnabled))
        XCTAssertEqual(model.selection, folder.entry.id)
        XCTAssertEqual(coordinator.menu(for: -1).items.map(\.title), ["New folder...", "Paste"])
        let cell = try XCTUnwrap(coordinator.outlineView(outline, viewFor: outline.tableColumns.first, item: folder))
        XCTAssertNil(cell.hitTest(NSPoint(x: 2, y: 2)))
        let writer = try XCTUnwrap(coordinator.outlineView(outline, pasteboardWriterForItem: try XCTUnwrap(coordinator.nodes[17])))
        XCTAssertTrue(writer.writableTypes(for: .general).contains(NSPasteboard.PasteboardType(ImageDragPayload.type)))
        let folderWriter = try XCTUnwrap(coordinator.outlineView(outline, pasteboardWriterForItem: folder) as? ImageFilePromise)
        XCTAssertEqual(folderWriter.fileType, "public.folder")

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("MacFloppy-Test-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        let payload = ImageDragPayload(documentID: model.documentID, itemID: 17)
        pasteboard.declareTypes([NSPasteboard.PasteboardType(ImageDragPayload.type)], owner: nil)
        XCTAssertTrue(pasteboard.setData(try JSONEncoder().encode(payload),
                                         forType: NSPasteboard.PasteboardType(ImageDragPayload.type)))
        XCTAssertTrue(model.receivePasteboard(pasteboard, into: 16))
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        XCTAssertEqual(try model.volume?.entry(id: 17).parentID, 16)
        XCTAssertTrue(model.hasUnsavedChanges)
    }

    @MainActor
    func testNativeDropRejectsAnotherImage() throws {
        _ = NSApplication.shared
        let volume = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Test"))
        let model = Model()
        model.volume = volume
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("MacFloppy-Test-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        let type = NSPasteboard.PasteboardType(ImageDragPayload.type)
        pasteboard.declareTypes([type], owner: nil)
        XCTAssertTrue(pasteboard.setData(try JSONEncoder().encode(
            ImageDragPayload(documentID: UUID(), itemID: 16)), forType: type))
        XCTAssertFalse(model.receivePasteboard(pasteboard, into: 2))
        XCTAssertNotNil(model.error)
    }

    @MainActor
    func testNativeDesktopFileDropImportsIntoFolder() async throws {
        _ = NSApplication.shared
        let empty = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Test"))
        let volume = try HFSVolume(data: empty.addingFolder(name: "Folder"))
        let model = Model()
        model.volume = volume
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Drag-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { XCTFail("Drop test cleanup failed: \(error)") }
        }
        let file = directory.appendingPathComponent("Desktop File")
        try Data("desktop contents".utf8).write(to: file)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("MacFloppy-Test-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(pasteboard.writeObjects([file as NSURL]))
        XCTAssertTrue(model.receivePasteboard(pasteboard, into: 16))
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        let imported = try XCTUnwrap(model.volume?.entry(id: 17))
        XCTAssertEqual(imported.parentID, 16)
        XCTAssertEqual(try model.volume?.data(for: imported), Data("desktop contents".utf8))
    }

    @MainActor
    func testSwiftUIDropMovesItemToRoot() async throws {
        _ = NSApplication.shared
        let empty = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Test"))
        let withFolder = try HFSVolume(data: empty.addingFolder(name: "Folder"))
        let volume = try HFSVolume(data: withFolder.addingFiles([
            HFSFileToImport(name: "Document", dataFork: Data([1]))
        ], to: 16))
        let model = Model()
        model.volume = volume
        let provider = NSItemProvider()
        let bytes = try JSONEncoder().encode(ImageDragPayload(documentID: model.documentID, itemID: 17))
        provider.registerDataRepresentation(forTypeIdentifier: ImageDragPayload.type, visibility: .all) { completion in
            completion(bytes, nil)
            return nil
        }
        XCTAssertTrue(model.receiveDrop([provider], into: 2))
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        XCTAssertEqual(try model.volume?.entry(id: 17).parentID, 2)
    }

    @MainActor
    func testFolderDropMovesSubtreeAndRejectsCycles() async throws {
        _ = NSApplication.shared
        let blank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Test"))
        let first = try HFSVolume(data: blank.addingFolder(name: "Source"))
        let second = try HFSVolume(data: first.addingFolder(name: "Target"))
        let nested = try HFSVolume(data: second.addingFolder(name: "Nested", to: 16))
        let model = Model()
        model.volume = nested
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("MacFloppy-Test-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        let type = NSPasteboard.PasteboardType(ImageDragPayload.type)
        pasteboard.declareTypes([type], owner: nil)
        XCTAssertTrue(pasteboard.setData(try JSONEncoder().encode(
            ImageDragPayload(documentID: model.documentID, itemID: 16)), forType: type))
        XCTAssertTrue(model.receivePasteboard(pasteboard, into: 17))
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        XCTAssertEqual(try model.volume?.entry(id: 16).parentID, 17)
        XCTAssertEqual(try model.volume?.entry(id: 18).parentID, 16)
        XCTAssertTrue(model.receivePasteboard(pasteboard, into: 18))
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(model.error)
        XCTAssertEqual(try model.volume?.entry(id: 16).parentID, 17)
    }

    @MainActor
    func testFinderFolderDropImportsSubtree() async throws {
        _ = NSApplication.shared
        let volume = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Test"))
        let model = Model()
        model.volume = volume
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-DragFolder-\(UUID())")
        let folder = root.appendingPathComponent("Folder")
        let nested = folder.appendingPathComponent("Nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer {
            do { try FileManager.default.removeItem(at: root) }
            catch { XCTFail("Drop test cleanup failed: \(error)") }
        }
        try Data([1, 2]).write(to: nested.appendingPathComponent("File"))
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("MacFloppy-Test-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(pasteboard.writeObjects([folder as NSURL]))
        XCTAssertTrue(model.receivePasteboard(pasteboard, into: 2))
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        let imported = try XCTUnwrap(model.volume?.entries.first { $0.name == "Folder" })
        let child = try XCTUnwrap(model.volume?.entries.first { $0.name == "Nested" })
        let file = try XCTUnwrap(model.volume?.entries.first { $0.name == "File" })
        XCTAssertEqual(imported.parentID, 2)
        XCTAssertEqual(child.parentID, imported.id)
        XCTAssertEqual(file.parentID, child.id)
        XCTAssertTrue(model.hasUnsavedChanges)
        let link = folder.appendingPathComponent("Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: nested)
        let before = try XCTUnwrap(model.volume?.sectorData)
        XCTAssertTrue(model.receivePasteboard(pasteboard, into: 2))
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.volume?.sectorData, before)
    }
}
