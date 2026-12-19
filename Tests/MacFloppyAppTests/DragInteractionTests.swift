import AppKit
import XCTest
import HFSCore
@testable import MacFloppyApp

final class DragInteractionTests: XCTestCase {
    func testLisaPackageRejectsInvalidData() throws {
        XCTAssertThrowsError(try LisaClipboard.decode(Data("not a package".utf8)))
        XCTAssertThrowsError(try LisaClipboard.decode(PropertyListEncoder().encode(LisaClipboard(items: []))))
        XCTAssertThrowsError(try LisaClipboard.decode(Data(count: LisaClipboard.maximumBytes + 1)))
    }

    @MainActor
    func testLisaDesktopViewSwitchAndDragWhenSamplesProvided() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_DESKTOP_SAMPLES"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_DESKTOP_SAMPLES to the Lisa snapshot folder.")
        }
        _ = NSApplication.shared
        let model = Model()
        model.showReadOnlyWarnings = { _ in }
        model.openImage(at: URL(fileURLWithPath: directory).appendingPathComponent("08-second-empty.dc42"))
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        let desktop = try XCTUnwrap(model.displayedReadOnlyVolume as? LisaDesktopVolume)
        let unsaved = try XCTUnwrap(desktop.entries.first { $0.name == "Second Calc" })
        let file = try XCTUnwrap(desktop.entries.first { $0.name == "Calc stuff" })
        model.selectedReadOnlyIDs = [unsaved.id]
        XCTAssertFalse(model.canExportReadOnlySelection)

        let outline = NSOutlineView()
        let coordinator = ReadOnlyOutline.Coordinator(model: model)
        coordinator.outline = outline
        outline.delegate = coordinator
        outline.dataSource = coordinator
        let nameColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        outline.addTableColumn(nameColumn)
        let sizeColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("size"))
        outline.addTableColumn(sizeColumn)
        coordinator.update(volume: desktop)
        let noDataNode = try XCTUnwrap(coordinator.nodes[unsaved.id])
        let nameCell = try XCTUnwrap(coordinator.outlineView(outline, viewFor: nameColumn, item: noDataNode) as? ImageOutlineCell)
        XCTAssertEqual(nameCell.toolTip, "LisaCalc document")
        XCTAssertEqual(coordinator.symbolName(for: unsaved), "tablecells")
        XCTAssertNotNil(nameCell.imageView?.image)
        let sizeCell = try XCTUnwrap(coordinator.outlineView(outline, viewFor: sizeColumn, item: noDataNode) as? ImageOutlineCell)
        XCTAssertEqual(sizeCell.textField?.stringValue, "—")
        let clipboard = try XCTUnwrap(desktop.entries.first { $0.name == "Clipboard" })
        let clipboardNode = try XCTUnwrap(coordinator.nodes[clipboard.id])
        let clipboardCell = try XCTUnwrap(coordinator.outlineView(outline, viewFor: nameColumn, item: clipboardNode) as? ImageOutlineCell)
        XCTAssertEqual(clipboardCell.toolTip, "Clipboard")
        XCTAssertEqual(coordinator.symbolName(for: clipboard), "clipboard")
        XCTAssertNotNil(coordinator.outlineView(outline, pasteboardWriterForItem: noDataNode) as? LisaFilePromise)
        model.selectedReadOnlyIDs = [file.id]
        let node = try XCTUnwrap(coordinator.nodes[file.id])
        let promise = try XCTUnwrap(coordinator.outlineView(outline, pasteboardWriterForItem: node) as? NSFilePromiseProvider)
        XCTAssertNotNil(promise.userInfo as? LisaPromiseWriter)
        let snapshot = try LisaVolume.snapshotDesktopDocument(in: try XCTUnwrap(model.lisaImageData), entryID: file.id)
        let writer = LisaPromiseWriter(volume: desktop, entry: file, snapshot: snapshot, choose: { _ in .raw })
        XCTAssertEqual(writer.filePromiseProvider(promise, fileNameForType: "public.data"), "Calc stuff")
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        var completed = false
        writer.filePromiseProvider(promise, writePromiseTo: destination) { error in
            XCTAssertNil(error)
            completed = true
        }
        XCTAssertTrue(completed)
        XCTAssertEqual(try Data(contentsOf: destination), try desktop.data(for: file))
        var overwriteError: Error?
        writer.filePromiseProvider(promise, writePromiseTo: destination) { overwriteError = $0 }
        XCTAssertNotNil(overwriteError)
        XCTAssertEqual(try Data(contentsOf: destination), try desktop.data(for: file))

        let emptySnapshot = try LisaVolume.snapshotDesktopDocument(in: try XCTUnwrap(model.lisaImageData),
                                                                    entryID: unsaved.id)
        let cancelled = LisaPromiseWriter(volume: desktop, entry: unsaved, snapshot: emptySnapshot,
                                          choose: { rawAvailable in
                                              XCTAssertFalse(rawAvailable)
                                              return .cancel
                                          })
        _ = cancelled.filePromiseProvider(promise, fileNameForType: "public.data")
        let cancelledURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var cancelError: Error?
        cancelled.filePromiseProvider(promise, writePromiseTo: cancelledURL) { cancelError = $0 }
        XCTAssertEqual((cancelError as? CocoaError)?.code, .userCancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cancelledURL.path))

        model.showsLisaDesktop = false
        XCTAssertTrue(model.selectedReadOnlyIDs.isEmpty)
        let raw = try XCTUnwrap(model.displayedReadOnlyVolume)
        coordinator.update(volume: raw)
        XCTAssertTrue(coordinator.nodes.values.contains { $0.entry.name == "{D101T3}" })
        XCTAssertFalse(coordinator.nodes.values.contains { $0.entry.name == "Calc stuff" })

        let image = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: image) }
        model.createImage(at: image, name: "New Disk")
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        XCTAssertNil(model.lisaDesktopVolume)
        XCTAssertNil(model.displayedReadOnlyVolume)
        XCTAssertNotNil(model.volume)
    }

    @MainActor
    func testLisaApplicationAppearsAsSingleDesktopObjectWhenSampleProvided() async throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_APPLICATION_IMAGE"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_APPLICATION_IMAGE to a Lisa application disk image.")
        }
        _ = NSApplication.shared
        let model = Model()
        model.showReadOnlyWarnings = { _ in }
        model.openImage(at: URL(fileURLWithPath: path))
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)

        let desktop = try XCTUnwrap(model.displayedReadOnlyVolume as? LisaDesktopVolume)
        let application = try XCTUnwrap(desktop.entries.first { desktop.icons[$0.id] == .tool })
        let backingFiles = desktop.entries.filter { $0.parentID == application.id }
        XCTAssertGreaterThan(backingFiles.count, 1)

        let outline = NSOutlineView()
        let coordinator = ReadOnlyOutline.Coordinator(model: model)
        coordinator.outline = outline
        outline.delegate = coordinator
        outline.dataSource = coordinator
        coordinator.update(volume: desktop)

        let applicationNode = try XCTUnwrap(coordinator.nodes[application.id])
        XCTAssertTrue(application.isExtractable)
        XCTAssertTrue(application.isDirectory)
        XCTAssertEqual(coordinator.outlineView(outline, numberOfChildrenOfItem: applicationNode), 0)
        XCTAssertFalse(coordinator.outlineView(outline, isItemExpandable: applicationNode))
        XCTAssertTrue(backingFiles.allSatisfy { coordinator.nodes[$0.id] == nil })
        let promise = try XCTUnwrap(
            coordinator.outlineView(outline, pasteboardWriterForItem: applicationNode) as? NSFilePromiseProvider
        )
        XCTAssertTrue(promise.userInfo is ReadOnlyPromiseWriter)
    }

    @MainActor
    func testStandardLisaCalcApplicationUsesGenericIconWhenSampleProvided() async throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_STANDARD_APP_IMAGE"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_STANDARD_APP_IMAGE to a LisaCalc disk image.")
        }
        _ = NSApplication.shared
        let model = Model()
        model.showReadOnlyWarnings = { _ in }
        model.openImage(at: URL(fileURLWithPath: path))
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)

        let desktop = try XCTUnwrap(model.displayedReadOnlyVolume as? LisaDesktopVolume)
        let application = try XCTUnwrap(desktop.entries.first {
            desktop.standardToolIcons[$0.id] == .calc
        })
        let outline = NSOutlineView()
        let coordinator = ReadOnlyOutline.Coordinator(model: model)
        coordinator.outline = outline
        coordinator.update(volume: desktop)

        XCTAssertEqual(coordinator.symbolName(for: application), "tablecells")
    }

    @MainActor
    func testLisaDeskAccessoryAppearsAsSingleDesktopObjectWhenSampleProvided() async throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_CLOCK_IMAGE"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_CLOCK_IMAGE to a Lisa OS image containing Clock.")
        }
        _ = NSApplication.shared
        let model = Model()
        model.showReadOnlyWarnings = { _ in }
        model.openImage(at: URL(fileURLWithPath: path))
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)

        let desktop = try XCTUnwrap(model.displayedReadOnlyVolume as? LisaDesktopVolume)
        let clock = try XCTUnwrap(desktop.entries.first {
            $0.name.caseInsensitiveCompare("Clock") == .orderedSame && desktop.icons[$0.id] == .clock
        })
        let backingFiles = desktop.entries.filter { $0.parentID == clock.id }
        XCTAssertGreaterThan(backingFiles.count, 1)

        let outline = NSOutlineView()
        let coordinator = ReadOnlyOutline.Coordinator(model: model)
        coordinator.outline = outline
        outline.delegate = coordinator
        outline.dataSource = coordinator
        coordinator.update(volume: desktop)

        let clockNode = try XCTUnwrap(coordinator.nodes[clock.id])
        XCTAssertTrue(clock.isDirectory)
        XCTAssertTrue(desktop.singleObjectIDs.contains(clock.id))
        XCTAssertEqual(coordinator.outlineView(outline, numberOfChildrenOfItem: clockNode), 0)
        XCTAssertFalse(coordinator.outlineView(outline, isItemExpandable: clockNode))
        XCTAssertTrue(backingFiles.allSatisfy { coordinator.nodes[$0.id] == nil })
    }

    @MainActor
    func testLisaApplicationIconIsRenderedAndCachedWhenSampleProvided() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_ICON_SAMPLES"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_ICON_SAMPLES to the Lisa application disk folder.")
        }
        _ = NSApplication.shared
        let model = Model()
        model.showReadOnlyWarnings = { _ in }
        model.openImage(at: URL(fileURLWithPath: directory).appendingPathComponent("label_list_for_7_7.dc42"))
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)

        let desktop = try XCTUnwrap(model.displayedReadOnlyVolume as? LisaDesktopVolume)
        let application = try XCTUnwrap(desktop.entries.first { entry in
            desktop.icons[entry.id] == .tool && (try? desktop.applicationIconData(for: entry.id)) != nil
        })
        let sourceIcon = try XCTUnwrap(try desktop.applicationIconData(for: application.id))
        let cacheDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let cache = LisaApplicationIconCache(directory: cacheDirectory)

        let outline = NSOutlineView()
        let coordinator = ReadOnlyOutline.Coordinator(model: model, lisaIconCache: cache)
        coordinator.outline = outline
        outline.delegate = coordinator
        outline.dataSource = coordinator
        let nameColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        outline.addTableColumn(nameColumn)
        coordinator.update(volume: desktop)

        let node = try XCTUnwrap(coordinator.nodes[application.id])
        let cell = try XCTUnwrap(coordinator.outlineView(outline, viewFor: nameColumn, item: node) as? ImageOutlineCell)
        XCTAssertEqual(cell.imageView?.image?.size, NSSize(width: 48, height: 32))
        XCTAssertEqual(try cache.data(forApplication: application.name), sourceIcon)
        XCTAssertEqual(try LisaApplicationIconCache(directory: cacheDirectory)
            .data(forApplication: application.name), sourceIcon)
    }

    @MainActor
    func testOpeningTwiggyImageAndDraggingFileWhenSampleProvided() async throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_TWIGGY_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_TWIGGY_SAMPLE to the Lisa Office System I Twiggy image.")
        }
        _ = NSApplication.shared
        let model = Model()
        var presentedWarnings: [String] = []
        model.showReadOnlyWarnings = { presentedWarnings = $0 }
        model.openImage(at: URL(fileURLWithPath: path))
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        let volume = try XCTUnwrap(model.readOnlyVolume)
        XCTAssertEqual(volume.formatDescription, "Lisa OS 1")
        XCTAssertFalse(presentedWarnings.isEmpty)
        XCTAssertEqual(presentedWarnings, volume.warnings)
        XCTAssertTrue(model.status.contains(presentedWarnings[0]))
        XCTAssertNil(model.volume)
        XCTAssertFalse(model.canSave)
        XCTAssertFalse(model.canInsertFiles)
        XCTAssertFalse(model.canWriteToFloppy)

        let file = try XCTUnwrap(volume.entries.first { !$0.isDirectory && $0.size > 0 })
        let outline = NSOutlineView()
        let coordinator = ReadOnlyOutline.Coordinator(model: model)
        coordinator.outline = outline
        outline.delegate = coordinator
        outline.dataSource = coordinator
        outline.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name")))
        coordinator.update(volume: volume)
        let node = try XCTUnwrap(coordinator.nodes[file.id])
        let promise = try XCTUnwrap(coordinator.outlineView(outline, pasteboardWriterForItem: node) as? NSFilePromiseProvider)
        let writer = try XCTUnwrap(promise.userInfo as? ReadOnlyPromiseWriter)
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        var completed = false
        writer.filePromiseProvider(promise, writePromiseTo: destination) { error in
            XCTAssertNil(error)
            completed = true
        }
        XCTAssertTrue(completed)
        XCTAssertEqual(try Data(contentsOf: destination), try volume.data(for: file))
    }

    @MainActor
    func testOpeningPascalImageAndDraggingFileWhenSampleProvided() async throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_PASCAL_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_PASCAL_SAMPLE to the MacWorks 3.0 boot image.")
        }
        _ = NSApplication.shared
        let model = Model()
        model.openImage(at: URL(fileURLWithPath: path))
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        let volume = try XCTUnwrap(model.readOnlyVolume)
        XCTAssertEqual(volume.formatDescription, "Pascal filesystem")
        XCTAssertEqual(volume.entries.count, 11)
        XCTAssertNil(model.volume)
        XCTAssertFalse(model.canSave)
        XCTAssertFalse(model.canInsertFiles)
        XCTAssertFalse(model.canWriteToFloppy)
        let entry = try XCTUnwrap(volume.entries.first { $0.name == "REVC/STUB.OBJ" })
        let outline = NSOutlineView()
        let coordinator = ReadOnlyOutline.Coordinator(model: model)
        coordinator.outline = outline
        outline.delegate = coordinator
        outline.dataSource = coordinator
        outline.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name")))
        coordinator.update(volume: volume)
        let node = try XCTUnwrap(coordinator.nodes[entry.id])
        let promise = try XCTUnwrap(coordinator.outlineView(outline, pasteboardWriterForItem: node) as? NSFilePromiseProvider)
        let writer = try XCTUnwrap(promise.userInfo as? ReadOnlyPromiseWriter)
        XCTAssertEqual(writer.filePromiseProvider(promise, fileNameForType: promise.fileType), "REVC:STUB.OBJ")
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        var completed = false
        writer.filePromiseProvider(promise, writePromiseTo: destination) { error in
            XCTAssertNil(error)
            completed = true
        }
        XCTAssertTrue(completed)
        XCTAssertEqual(try Data(contentsOf: destination), try volume.data(for: entry))
    }

    @MainActor
    func testOpeningUnrecognizedDiskShowsDataWithoutEnablingOperations() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var bytes = Data(repeating: 0, count: 409_600)
        bytes[0] = 1
        try bytes.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let model = Model()
        model.volume = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Previous"))
        model.openImage(at: url)
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        XCTAssertNil(model.volume)
        XCTAssertNil(model.readOnlyVolume)
        XCTAssertEqual(model.unrecognizedImage?.hasData, true)
        XCTAssertTrue(model.status.contains("contains data"))
        XCTAssertFalse(model.canSave)
        XCTAssertFalse(model.canInsertFiles)
        XCTAssertFalse(model.canWriteToFloppy)
    }

    @MainActor
    func testOpeningLisaImageWhenSampleProvided() async throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_SAMPLE to a tagged Lisa OS 2/3 sample.")
        }
        let model = Model()
        model.volume = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Previous"))
        model.selectedReadOnlyIDs = [123]
        model.openImage(at: URL(fileURLWithPath: path))
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        XCTAssertNotNil(model.readOnlyVolume)
        XCTAssertTrue(model.selectedReadOnlyIDs.isEmpty)
        XCTAssertNil(model.volume)
        XCTAssertFalse(model.canSave)
        XCTAssertFalse(model.canInsertFiles)
        XCTAssertFalse(model.canWriteToFloppy)
        XCTAssertTrue(model.status.contains("read-only") || model.status.contains("Document editing is supported"))
    }

    @MainActor
    func testLisaDeletionIsStagedAndSavedAsCopyWhenSamplesProvided() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_DESKTOP_SAMPLES"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_DESKTOP_SAMPLES to the Lisa snapshot folder.")
        }
        let source = URL(fileURLWithPath: directory).appendingPathComponent("04-trash.dc42")
        let original = try Data(contentsOf: source)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: output) }
        let model = Model()
        model.openImage(at: source)
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        let desktop = try XCTUnwrap(model.lisaDesktopVolume)
        let entry = try XCTUnwrap(desktop.entries.first { $0.name == "Test one" })
        model.selectedReadOnlyIDs = [entry.id]
        XCTAssertTrue(model.canDeleteSelection)
        model.deleteLisaDocuments([entry.id])
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        XCTAssertTrue(model.hasUnsavedChanges)
        XCTAssertTrue(model.canSave)
        XCTAssertFalse(try XCTUnwrap(model.lisaDesktopVolume).entries.contains { $0.name == "Test one" })
        XCTAssertEqual(try Data(contentsOf: source), original)
        model.saveImage(asCopy: true, to: output)
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        XCTAssertFalse(model.hasUnsavedChanges)
        XCTAssertEqual(try Data(contentsOf: source), original)
        let result = try LisaVolume(data: Data(contentsOf: output))
        XCTAssertFalse(try XCTUnwrap(LisaDesktopVolume(volume: result)).entries.contains { $0.name == "Test one" })
    }

    @MainActor
    func testLisaCopyPasteLeavesSourceUntouchedWhenSamplesProvided() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_COPY_SAMPLES"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_COPY_SAMPLES to the LisaEm copy snapshot folder.")
        }
        let folder = URL(fileURLWithPath: directory)
        let sourceURL = folder.appendingPathComponent("13-before copy source.dc42")
        let targetURL = folder.appendingPathComponent("14-before copy target.dc42")
        let originalSource = try Data(contentsOf: sourceURL)
        let originalTarget = try Data(contentsOf: targetURL)
        let source = Model()
        let target = Model()
        source.openImage(at: sourceURL)
        target.openImage(at: targetURL)
        while source.busy || target.busy { try await Task.sleep(for: .milliseconds(10)) }
        let sourceDesktop = try XCTUnwrap(source.lisaDesktopVolume)
        let sourceEntry = try XCTUnwrap(sourceDesktop.entries.first { $0.name == "Third Calc" })
        let bytes = try sourceDesktop.data(for: sourceEntry)
        source.selectedReadOnlyIDs = [sourceEntry.id]
        let clipboard = NSPasteboard(name: NSPasteboard.Name(UUID().uuidString))
        defer { clipboard.releaseGlobally() }
        source.copySelection(to: clipboard)
        XCTAssertNil(source.error)
        target.pasteItems(from: clipboard)
        while target.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(target.error)
        let copied = try XCTUnwrap(target.lisaDesktopVolume)
        let copiedEntry = try XCTUnwrap(copied.entries.first { $0.name == "Third Calc" })
        XCTAssertEqual(try copied.data(for: copiedEntry), bytes)
        XCTAssertTrue(target.hasUnsavedChanges)
        XCTAssertFalse(source.hasUnsavedChanges)
        XCTAssertEqual(try Data(contentsOf: sourceURL), originalSource)
        XCTAssertEqual(try Data(contentsOf: targetURL), originalTarget)

        let snapshot = try LisaVolume.snapshotDesktopDocument(in: originalSource, entryID: sourceEntry.id)
        let writer = LisaPromiseWriter(volume: sourceDesktop, entry: sourceEntry, snapshot: snapshot, choose: { _ in .package })
        let promise = LisaFilePromise(writer: writer, payload: try PropertyListEncoder().encode(LisaClipboard(items: [snapshot])))
        XCTAssertEqual(writer.filePromiseProvider(promise, fileNameForType: "public.data"), "Third Calc.macfloppylisa")
        let package = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("macfloppylisa")
        defer { try? FileManager.default.removeItem(at: package) }
        var exportError: Error?
        writer.filePromiseProvider(promise, writePromiseTo: package) { exportError = $0 }
        XCTAssertNil(exportError)
        let restored = Model()
        restored.openImage(at: targetURL)
        while restored.busy { try await Task.sleep(for: .milliseconds(10)) }
        clipboard.clearContents()
        XCTAssertTrue(clipboard.writeObjects([package as NSURL]))
        restored.pasteItems(from: clipboard)
        while restored.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(restored.error)
        let restoredDesktop = try XCTUnwrap(restored.lisaDesktopVolume)
        let restoredEntry = try XCTUnwrap(restoredDesktop.entries.first { $0.name == "Third Calc" })
        XCTAssertEqual(try restoredDesktop.data(for: restoredEntry), bytes)
    }

    @MainActor
    func testLisaOS2CopyAndSaveWhenSamplesProvided() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_OS2_SNAPSHOTS"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_OS2_SNAPSHOTS to the Lisa OS 2 snapshot folder.")
        }
        let folder = URL(fileURLWithPath: directory)
        let sourceURL = folder.appendingPathComponent("08-source.image")
        let targetURL = folder.appendingPathComponent("10-destination-snapshot.image")
        let sourceData = try Data(contentsOf: sourceURL)
        let targetData = try Data(contentsOf: targetURL)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: output) }
        let source = Model()
        let target = Model()
        source.openImage(at: sourceURL)
        target.openImage(at: targetURL)
        while source.busy || target.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(source.error)
        XCTAssertNil(target.error)
        let desktop = try XCTUnwrap(source.lisaDesktopVolume)
        let entry = try XCTUnwrap(desktop.entries.first { $0.name == "source" })
        let contents = try desktop.data(for: entry)
        source.selectedReadOnlyIDs = [entry.id]
        let clipboard = NSPasteboard(name: NSPasteboard.Name(UUID().uuidString))
        defer { clipboard.releaseGlobally() }
        source.copySelection(to: clipboard)
        XCTAssertNil(source.error)
        target.pasteItems(from: clipboard)
        while target.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(target.error)
        let copied = try XCTUnwrap(target.lisaDesktopVolume)
        let copiedEntry = try XCTUnwrap(copied.entries.first { $0.name == "source" })
        XCTAssertEqual(try copied.data(for: copiedEntry), contents)
        XCTAssertTrue(target.hasUnsavedChanges)
        XCTAssertFalse(source.hasUnsavedChanges)
        target.saveImage(asCopy: true, to: output)
        while target.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(target.error)
        let saved = try XCTUnwrap(LisaDesktopVolume(volume: LisaVolume(data: Data(contentsOf: output))))
        XCTAssertEqual(try saved.data(for: XCTUnwrap(saved.entries.first { $0.name == "source" })), contents)
        XCTAssertEqual(try Data(contentsOf: sourceURL), sourceData)
        XCTAssertEqual(try Data(contentsOf: targetURL), targetData)
        let current = try XCTUnwrap(target.lisaDesktopVolume?.entries.first { $0.name == "source" })
        target.selectedReadOnlyIDs = [current.id]
        target.deleteLisaDocuments([current.id])
        while target.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(target.error)
        XCTAssertTrue(target.hasUnsavedChanges)
        XCTAssertFalse(try XCTUnwrap(target.lisaDesktopVolume).entries.contains { $0.name == "source" })
    }

    @MainActor
    func testLisaFilePromiseWhenSampleProvided() throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_SAMPLE to a tagged Lisa OS 2/3 sample.")
        }
        _ = NSApplication.shared
        let volume = try LisaVolume(data: Data(contentsOf: URL(fileURLWithPath: path)))
        let file = try XCTUnwrap(volume.entries.first { !$0.isDirectory })
        let model = Model()
        model.readOnlyVolume = volume
        let outline = NSOutlineView()
        let coordinator = ReadOnlyOutline.Coordinator(model: model)
        coordinator.outline = outline
        outline.delegate = coordinator
        outline.dataSource = coordinator
        outline.allowsMultipleSelection = true
        outline.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name")))
        coordinator.update(volume: volume)
        let node = try XCTUnwrap(coordinator.nodes[file.id])
        outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: node)), byExtendingSelection: false)
        XCTAssertEqual(model.selectedReadOnlyIDs, [file.id])
        let promise = try XCTUnwrap(coordinator.outlineView(outline, pasteboardWriterForItem: node) as? NSFilePromiseProvider)
        let writer = try XCTUnwrap(promise.userInfo as? ReadOnlyPromiseWriter)
        XCTAssertEqual(promise.fileType, "public.data")
        let name = writer.filePromiseProvider(promise, fileNameForType: promise.fileType)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent(name)
        var completed = false
        writer.filePromiseProvider(promise, writePromiseTo: output) { error in
            XCTAssertNil(error)
            completed = true
        }
        XCTAssertTrue(completed)
        XCTAssertEqual(try Data(contentsOf: output), try volume.data(for: file))
        writer.filePromiseProvider(promise, writePromiseTo: output) { error in
            XCTAssertNotNil(error)
        }
        XCTAssertEqual(try Data(contentsOf: output), try volume.data(for: file))
        model.busy = true
        XCTAssertNil(coordinator.outlineView(outline, pasteboardWriterForItem: node))
    }

    @MainActor
    func testRebuildDesktopStagesChangesAndFailureIsAtomic() async throws {
        let model = Model()
        model.volume = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Disk"))
        model.rebuildFinderDesktop()
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        XCTAssertTrue(model.hasUnsavedChanges)
        let desktop = try XCTUnwrap(model.volume?.entries.first { $0.fileTypeName == "FNDR" && $0.creatorName == "ERIK" })
        XCTAssertGreaterThan(desktop.resourceSize, 0)
        model.rebuildFinderDesktop()
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        XCTAssertTrue(model.status.contains("already up to date"))

        let blank = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Full"))
        let full = try HFSVolume(data: blank.addingFiles([
            HFSFileToImport(name: "Filler", dataFork: Data(repeating: 1, count: blank.freeAllocationBlocks * blank.allocationBlockSize))
        ]))
        let failed = Model()
        failed.volume = full
        failed.rebuildFinderDesktop()
        while failed.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(failed.error)
        XCTAssertFalse(failed.hasUnsavedChanges)
        XCTAssertEqual(failed.volume?.sectorData, full.sectorData)
    }

    @MainActor
    func testImportFailsAtomicallyWhenDesktopCannotSynchronize() async throws {
        let destination = Model()
        destination.volume = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Disk"))
        destination.rebuildFinderDesktop()
        while destination.busy { try await Task.sleep(for: .milliseconds(10)) }
        let before = try XCTUnwrap(destination.volume)
        var info = Data(repeating: 0, count: 32)
        info.replaceSubrange(0..<8, with: Data("APPLTEST".utf8))
        info[8] = 0x20
        let source = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Source"))
        let populated = try HFSVolume(data: source.addingFiles([
            HFSFileToImport(name: "Bad Bundle", dataFork: Data(), resourceFork: Data([1]), finderInfo: info)
        ]))
        let item = try XCTUnwrap(populated.entries.first { $0.name == "Bad Bundle" })
        let copied = try populated.copiedItems(ids: [item.id])
        destination.importCopiedItems(into: 2) { copied }
        while destination.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(destination.error)
        XCTAssertEqual(destination.volume?.sectorData, before.sectorData)
        XCTAssertNil(destination.volume?.entries.first { $0.name == "Bad Bundle" })
    }

    @MainActor
    func testInlineRenameAndCancel() async throws {
        _ = NSApplication.shared
        for cancel in [true, false] {
            let blank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Disk"))
            let volume = try HFSVolume(data: blank.addingFiles([
                HFSFileToImport(name: "Original", dataFork: Data([1]))
            ]))
            let model = Model()
            model.volume = volume
            let outline = ImageOutlineView(frame: NSRect(x: 0, y: 0, width: 800, height: 200))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 200),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView?.addSubview(outline)
            outline.allowsMultipleSelection = true
            ImageOutline.configureColumns(outline)
            let coordinator = ImageOutline.Coordinator(model: model)
            coordinator.outline = outline
            outline.actionCoordinator = coordinator
            outline.delegate = coordinator
            outline.dataSource = coordinator
            coordinator.update(volume: volume)
            outline.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            outline.layoutSubtreeIfNeeded()
            let cell = try XCTUnwrap(outline.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView)
            let field = try XCTUnwrap(cell.textField)
            cell.layoutSubtreeIfNeeded()
            let point = outline.convert(NSPoint(x: 5, y: field.bounds.midY), from: field)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown,
                                                         location: outline.convert(point, to: nil),
                                                         modifierFlags: [], timestamp: 0,
                                                         windowNumber: window.windowNumber, context: nil,
                                                         eventNumber: 0, clickCount: 2, pressure: 1))
            outline.mouseDown(with: event)
            XCTAssertTrue(field.isEditable)
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.string = "Renamed"
            if cancel {
                XCTAssertTrue(coordinator.control(field, textView: editor,
                                                   doCommandBy: #selector(NSResponder.cancelOperation(_:))))
            } else {
                window.makeFirstResponder(outline)
            }
            try await Task.sleep(for: .milliseconds(10))
            while model.busy { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(model.error)
            XCTAssertEqual(try model.volume?.entry(id: 16).name, cancel ? "Original" : "Renamed")
            XCTAssertEqual(model.hasUnsavedChanges, !cancel)
        }
    }

    @MainActor
    func testVolumeRenameIsStagedAndInvalidNameIsReported() async throws {
        let model = Model()
        model.volume = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Untitled"))
        model.renameVolume("New Disk")
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.volume?.volumeName, "New Disk")
        XCTAssertTrue(model.hasUnsavedChanges)
        model.renameVolume("invalid:name")
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.volume?.volumeName, "New Disk")
    }

    @MainActor
    func testEmptyWindowDropOpensImagesAndImportsRemainingItems() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Drop-\(UUID()).img")
        let data = try HFSVolume.blankMFSImage(name: "Dropped")
        try data.write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        let secondURL = url.deletingLastPathComponent().appendingPathComponent("Second-\(UUID()).dsk")
        try data.write(to: secondURL, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: secondURL) }
        func provider(for url: URL) -> NSItemProvider {
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: "public.file-url", visibility: .all) { completion in
                completion(url.dataRepresentation, nil)
                return nil
            }
            return provider
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Mixed-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("Document.txt")
        try Data("hello".utf8).write(to: fileURL)
        let destination = directory.appendingPathComponent("Result.img")
        let model = Model()
        var prompted = false
        var requestedImages: [URL] = []
        model.presentNewImagePanel = { panel, completion in
            prompted = true
            let picker = panel.accessoryView?.subviews.compactMap { $0 as? NSPopUpButton }.first
            XCTAssertEqual(picker?.titleOfSelectedItem, "HFS - 1.44 MB")
            XCTAssertTrue(panel.message.contains("dropped files"))
            completion(.OK, destination)
        }
        XCTAssertTrue(model.receiveImageOpenDrop([provider(for: url), provider(for: fileURL), provider(for: secondURL)]) {
            requestedImages.append($0)
        })
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(prompted)
        XCTAssertEqual(requestedImages, [url, secondURL])
        XCTAssertNil(model.error)
        let volume = try XCTUnwrap(model.volume)
        XCTAssertNotNil(volume.entries.first { $0.name == "Document.txt" })
        XCTAssertNil(volume.entries.first { $0.name == url.lastPathComponent })
        XCTAssertNil(volume.entries.first { $0.name == secondURL.lastPathComponent })
        XCTAssertEqual(model.source, destination)
        XCTAssertEqual(try Data(contentsOf: url), data)
        XCTAssertEqual(try Data(contentsOf: secondURL), data)

        let imagesOnly = Model()
        prompted = false
        imagesOnly.presentNewImagePanel = { _, completion in
            prompted = true
            completion(.cancel, nil)
        }
        requestedImages = []
        XCTAssertTrue(imagesOnly.receiveImageOpenDrop([provider(for: url), provider(for: secondURL)]) {
            requestedImages.append($0)
        })
        while imagesOnly.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(requestedImages, [url, secondURL])
        XCTAssertFalse(prompted)
        XCTAssertNil(imagesOnly.volume)
    }

    @MainActor
    func testNewImagePanelReturnsBeforeUserRespondsAndCancellationUnlocksWindow() throws {
        let model = Model()
        var respond: ((NSApplication.ModalResponse, URL?) -> Void)?
        model.presentNewImagePanel = { _, completion in respond = completion }
        model.createBlankImage(importing: [URL(fileURLWithPath: "/tmp/Document.txt")])
        XCTAssertTrue(model.busy)
        XCTAssertNil(model.volume)
        let completion = try XCTUnwrap(respond)
        completion(.cancel, nil)
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.volume)
        XCTAssertNil(model.source)
        XCTAssertNil(model.error)
    }

    @MainActor
    func testCreatingImageFromDroppedFilesSavesPopulatedDefaultHFSAndFailsAtomically() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-NewDrop-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("Folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent("Document")
        let contents = Data("dropped contents".utf8)
        try contents.write(to: file)
        let destination = directory.appendingPathComponent("Created.img")
        let model = Model()
        model.createImage(at: destination, name: "Created", importing: [folder])
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        let volume = try XCTUnwrap(model.volume)
        XCTAssertEqual(volume.fileSystem, .hfs)
        XCTAssertEqual(volume.sectorData.count, 1_474_560)
        let entry = try XCTUnwrap(volume.entries.first { $0.name == "Document" })
        let parent = try volume.entry(id: entry.parentID)
        XCTAssertEqual(parent.name, "Folder")
        XCTAssertEqual(try volume.data(for: entry), contents)
        XCTAssertEqual(try Data(contentsOf: destination), volume.sectorData)
        XCTAssertFalse(model.hasUnsavedChanges)

        let tooLarge = directory.appendingPathComponent("Too Large")
        try Data(repeating: 1, count: 1_474_560).write(to: tooLarge)
        let failedDestination = directory.appendingPathComponent("Failed.img")
        let failed = Model()
        failed.createImage(at: failedDestination, name: "Failed", importing: [tooLarge])
        while failed.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(failed.error)
        XCTAssertNil(failed.volume)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failedDestination.path))
        XCTAssertEqual(try Data(contentsOf: file), contents)
    }

    @MainActor
    func testFolderDropTargetCoversIconNameAndRemainingColumns() throws {
        let empty = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Test"))
        let folderVolume = try HFSVolume(data: empty.addingFolder(name: "Folder"))
        let volume = try HFSVolume(data: folderVolume.addingFiles([
            HFSFileToImport(name: "File", dataFork: Data([1]))
        ]))
        let model = Model()
        model.volume = volume
        let outline = ImageOutlineView(frame: NSRect(x: 0, y: 0, width: 1000, height: 300))
        ImageOutline.configureColumns(outline)
        let coordinator = ImageOutline.Coordinator(model: model)
        coordinator.outline = outline
        outline.delegate = coordinator
        outline.dataSource = coordinator
        coordinator.update(volume: volume)
        let folder = try XCTUnwrap(coordinator.nodes[16])
        let row = outline.rect(ofRow: outline.row(forItem: folder))
        for x in [20.0, 100.0, 600.0] {
            XCTAssertEqual(coordinator.folderDropTarget(in: outline, at: NSPoint(x: x, y: row.midY))?.entry.id, 16)
        }
        let file = try XCTUnwrap(coordinator.nodes[17])
        let fileRow = outline.rect(ofRow: outline.row(forItem: file))
        XCTAssertNil(coordinator.folderDropTarget(in: outline, at: NSPoint(x: 20, y: fileRow.midY)))
        XCTAssertNil(coordinator.folderDropTarget(in: outline, at: NSPoint(x: 20, y: 290)))
    }

    @MainActor
    func testOpeningDamagedMFSReportsHiddenFilesAndDisablesEditing() async throws {
        let empty = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Disk"))
        var image = try empty.addingFiles([
            HFSFileToImport(name: "Bad", dataFork: Data([1])),
            HFSFileToImport(name: "Good", dataFork: Data([2]))
        ])
        image[2048 + 28] = 0xff
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Recovery-\(UUID()).img")
        try image.write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        let model = Model()
        var warnings: [String] = []
        model.showRecoveryWarnings = { warnings = $0 }
        model.openImage(at: url)
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        XCTAssertTrue(warnings.contains { $0.contains("Bad") })
        XCTAssertNil(model.volume?.entries.first { $0.name == "Bad" })
        XCTAssertNotNil(model.volume?.entries.first { $0.name == "Good" })
        XCTAssertFalse(model.canInsertFiles)
        XCTAssertFalse(model.canReplaceFork)
        XCTAssertFalse(model.canSave)
        XCTAssertEqual(try Data(contentsOf: url), image)
    }

    @MainActor
    func testNameColumnAbsorbsWindowWidthChanges() {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 900, height: 300))
        let outline = ImageOutlineView(frame: scroll.contentView.bounds)
        outline.autoresizingMask = [.width]
        scroll.documentView = outline
        ImageOutline.configureColumns(outline)
        outline.sizeToFit()
        let initial = outline.tableColumns.map(\.width)
        scroll.setFrameSize(NSSize(width: 1200, height: 300))
        scroll.layoutSubtreeIfNeeded()
        let expanded = outline.tableColumns.map(\.width)
        XCTAssertGreaterThan(expanded[0], initial[0])
        for index in 1..<initial.count { XCTAssertEqual(expanded[index], initial[index], accuracy: 0.1) }
        scroll.setFrameSize(NSSize(width: 900, height: 300))
        scroll.layoutSubtreeIfNeeded()
        for (actual, expected) in zip(outline.tableColumns.map(\.width), initial) {
            XCTAssertEqual(actual, expected, accuracy: 0.1)
        }
    }

    @MainActor
    func testOpeningMFSImageAllowsCopyButDisablesEditingWhenEnabled() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MACFLOPPY_MFS_SAMPLES"] else {
            throw XCTSkip("Set MACFLOPPY_MFS_SAMPLES to test opening the Mac Gallery MFS images.")
        }
        let url = URL(fileURLWithPath: directory).appendingPathComponent("Mac Gallery Disk 1.img")
        let original = try Data(contentsOf: url)
        let model = Model()
        model.openImage(at: url)
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        XCTAssertEqual(model.volume?.fileSystem, .mfs)
        XCTAssertTrue(model.status.contains("Files can be added"))
        XCTAssertFalse(model.status.contains("Sector tags present"))
        XCTAssertTrue(model.canInsertFiles)
        XCTAssertTrue(model.canEditFolders)
        XCTAssertTrue(model.canReplaceFork)
        XCTAssertFalse(model.canSave)
        XCTAssertFalse(model.hasUnsavedChanges)
        let file = try XCTUnwrap(model.volume?.entries.first { $0.name == "Animals" })
        model.selectedIDs = [file.id]
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("MacFloppy-MFS-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        model.copySelection(to: pasteboard)
        XCTAssertNil(model.error)
        let target = Model()
        target.volume = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Target"))
        target.pasteItems(from: pasteboard)
        while target.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(target.error)
        let copy = try XCTUnwrap(target.volume?.entries.first { $0.name == "Animals" })
        XCTAssertEqual(try target.volume?.data(for: copy), try model.volume?.data(for: file))
        XCTAssertEqual(copy.finderInfo, file.finderInfo)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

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
    func testMFSFolderClipboardAndMove() async throws {
        let blank = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Disk"))
        var sourceVolume = try HFSVolume(data: blank.addingFolder(name: "Folder"))
        let folder = try XCTUnwrap(sourceVolume.entries.first { $0.name == "Folder" })
        sourceVolume = try HFSVolume(data: sourceVolume.addingFiles([
            HFSFileToImport(name: "Document", dataFork: Data([1]), resourceFork: Data([2]))
        ], to: folder.id))
        let source = Model()
        source.volume = sourceVolume
        source.selection = folder.id
        let target = Model()
        target.volume = try HFSVolume(data: blank.addingFolder(name: "Target"))
        let destination = try XCTUnwrap(target.volume?.entries.first { $0.name == "Target" })
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("MacFloppy-MFS-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        source.copySelection(to: pasteboard)
        target.pasteItems(from: pasteboard, into: destination.id)
        while target.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(target.error)
        let copy = try XCTUnwrap(target.volume?.entries.first { $0.name == "Folder" })
        let document = try XCTUnwrap(target.volume?.entries.first { $0.name == "Document" })
        XCTAssertEqual(copy.parentID, destination.id)
        XCTAssertEqual(document.parentID, copy.id)
        XCTAssertEqual(try target.volume?.data(for: document, fork: .resource), Data([2]))
        target.moveItems([copy.id], to: 2)
        while target.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(target.error)
        XCTAssertEqual(target.volume?.entries.first { $0.id == copy.id }?.parentID, 2)
        XCTAssertEqual(source.volume?.sectorData, sourceVolume.sectorData)
        let dragTarget = Model()
        dragTarget.volume = blank
        let payload = ImageDragPayload(documentID: source.documentID, itemID: folder.id,
                                       copiedItem: try sourceVolume.copiedItems(ids: [folder.id]).first)
        let dragboard = NSPasteboard(name: NSPasteboard.Name("MacFloppy-MFS-Drag-\(UUID())"))
        defer { dragboard.releaseGlobally() }
        dragboard.declareTypes([NSPasteboard.PasteboardType(ImageDragPayload.type)], owner: nil)
        XCTAssertTrue(dragboard.setData(try JSONEncoder().encode(payload), forType: NSPasteboard.PasteboardType(ImageDragPayload.type)))
        XCTAssertEqual(dragTarget.imageDragOperation(for: dragboard), .copy)
        XCTAssertEqual(source.imageDragOperation(for: dragboard), .move)
        XCTAssertTrue(dragTarget.receivePasteboard(dragboard, into: 2))
        while dragTarget.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(dragTarget.error)
        let draggedFolder = try XCTUnwrap(dragTarget.volume?.entries.first { $0.name == "Folder" })
        XCTAssertEqual(dragTarget.volume?.entries.first { $0.name == "Document" }?.parentID, draggedFolder.id)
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
        XCTAssertFalse(try XCTUnwrap(menu.item(withTitle: "Replace data fork...")).isEnabled)
        XCTAssertFalse(try XCTUnwrap(menu.item(withTitle: "Replace resource fork...")).isEnabled)
        outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: try XCTUnwrap(coordinator.nodes[16]))),
                                 byExtendingSelection: false)
        let singleMenu = coordinator.menu(for: outline.row(forItem: try XCTUnwrap(coordinator.nodes[16])))
        XCTAssertTrue(try XCTUnwrap(singleMenu.item(withTitle: "Replace data fork...")).isEnabled)
        XCTAssertTrue(try XCTUnwrap(singleMenu.item(withTitle: "Replace resource fork...")).isEnabled)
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
        XCTAssertEqual(menu.items.map(\.title), ["New folder...", "Copy", "Paste", "Replace data fork...",
                                                "Replace resource fork...", "Rename...", "Move to folder...", "Delete..."])
        XCTAssertTrue(menu.items.filter { !$0.title.hasPrefix("Replace ") }.allSatisfy(\.isEnabled))
        XCTAssertTrue(menu.items.filter { $0.title.hasPrefix("Replace ") }.allSatisfy { !$0.isEnabled })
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
