import SwiftUI
import AppKit
import HFSCore
import FloppyIO
import UniformTypeIdentifiers

private struct PreparedImage: Sendable {
    let volume: HFSVolume
    let catalog: ImageIconCatalog
    let image: Data
    let saved: Data
    let legacyRepair: Bool
    let catalogRepair: Bool
}

@MainActor
final class Model: ObservableObject {
    @Published var volume: HFSVolume?
    @Published var source: URL?
    @Published var selection: UInt32? {
        didSet { selectedIDs = selection.flatMap { $0 == 2 ? nil : $0 }.map { [$0] } ?? [] }
    }
    @Published var selectedIDs: Set<UInt32> = []
    @Published var busy = false
    @Published var error: String?
    @Published var status = "Open a raw or Disk Copy 4.2 classic-HFS image to inspect or export it."
    @Published var icons: [UInt32: NSImage] = [:]
    @Published var thumbnailIDs: Set<UInt32> = []
    @Published var iconDiagnostics: [UInt32: String] = [:]
    @Published var hasUnsavedChanges = false
    private var imageData: Data?
    private var savedImageData: Data?
    private var requiresSaveAs = false
    private(set) var documentID = UUID()
    var confirmCatalogRepair: () -> Bool = {
        let alert = NSAlert()
        alert.messageText = "Open a repaired copy in memory?"
        alert.informativeText = "Damaged catalog leaf offsets can be reconstructed and the resulting image passes structural checks. This cannot verify file contents or recover other damage. Keep the original and test a separate copy. Save As is required."
        alert.addButton(withTitle: "Open Repaired Copy")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    var canSave: Bool { !busy && hasUnsavedChanges && source != nil && !requiresSaveAs }

    func confirmDiscardChanges() -> Bool {
        guard hasUnsavedChanges else { return true }
        let alert = NSAlert()
        alert.messageText = "Discard unsaved image changes?"
        alert.informativeText = "Use Save or Save As to keep the edits to \(source?.lastPathComponent ?? "this image"). Pending edits have not been saved."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Discard changes")
        return alert.runModal() == .alertSecondButtonReturn
    }

    var canInsertFiles: Bool {
        !busy && volume?.cleanlyUnmounted == true && volume?.supportsForkReplacement == true
    }

    var insertionDirectory: HFSEntry? {
        guard let volume else { return nil }
        let selected = volume.entries.first { $0.id == selection }
        let id = selected.map { $0.isDirectory ? $0.id : $0.parentID } ?? 2
        return volume.entries.first { $0.id == id && $0.isDirectory }
    }

    private func loadIcons(_ catalog: ImageIconCatalog) {
        icons = [:]
        thumbnailIDs = catalog.thumbnailIDs
        iconDiagnostics = catalog.diagnostics
        for (id, data) in catalog.icons {
            if let image = NSImage(data: data), image.isValid {
                icons[id] = image
            } else {
                iconDiagnostics[id] = "macOS could not decode the recovered classic icon family."
            }

        }
    }

    func applyCopiedImage(_ image: Data, volume: HFSVolume, catalog: ImageIconCatalog, destination: UInt32) {
        self.volume = volume
        imageData = image
        hasUnsavedChanges = true
        selection = destination
        loadIcons(catalog)
        status = "Pasted items in memory. Use Save or Save As to keep the changes."
    }

    func openImage() {
        guard !busy else { return }
        guard confirmDiscardChanges() else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose a raw or Disk Copy 4.2 HFS image (.img, .image, etc.). Physical disks are captured using the bundled CLI."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openImage(at: url)
    }

    func openImage(at url: URL) {
        guard !busy else { return }
        busy = true
        status = "Opening \(url.lastPathComponent)..."
        Task {
            do {
                let result = try await Task.detached { () -> PreparedImage in
                    let image = try MediaIO.readImage(url)
                    let original: HFSVolume
                    do {
                        original = try HFSVolume(data: image)
                    } catch let HFSError.invalid(reason)
                        where reason == "invalid first record offset" || reason == "invalid leaf record boundaries" {
                        do {
                            let repaired = try HFSVolume.repairingCatalogLeafOffsets(in: image)
                            let volume = try HFSVolume(data: repaired)
                            return PreparedImage(volume: volume, catalog: ImageIconCatalog(volume: volume),
                                                 image: repaired, saved: image, legacyRepair: false, catalogRepair: true)
                        } catch {
                            throw MediaError.message("""
                                B-tree record boundaries are damaged. Offset repair refused:

                                \(error)

                                An emulator may mount the disk without checking every catalog record, or tolerate damage until the affected file is accessed. Mounting alone does not establish that all files are intact. MacFloppy validates every file's fork mapping before opening the image and will not guess missing metadata.

                                The original is unchanged. Keep it as-is; try exporting accessible files from the emulator to a new disk, or obtain a clean copy.
                                """)
                        }
                    }
                    let repaired = try original.repairingLegacyBlankImageMetadata()
                    let volume = try repaired.map { try HFSVolume(data: $0) } ?? original
                    return PreparedImage(volume: volume, catalog: ImageIconCatalog(volume: volume),
                                         image: repaired ?? image, saved: image,
                                         legacyRepair: repaired != nil, catalogRepair: false)
                }.value
                if result.catalogRepair && !confirmCatalogRepair() {
                    status = "Repair cancelled; the original image is unchanged."
                    busy = false
                    return
                }
                volume = result.volume
                source = url
                selection = nil
                imageData = result.image
                savedImageData = result.saved
                hasUnsavedChanges = result.legacyRepair || result.catalogRepair
                requiresSaveAs = result.catalogRepair
                documentID = UUID()
                loadIcons(result.catalog)
                status = result.volume.cleanlyUnmounted ? "Opened (\(result.volume.imageFormat.rawValue)): \(url.lastPathComponent). Edits stay in memory until Save or Save As."
                    : "Warning: not cleanly unmounted. Recovery reads only; writes are refused."
                if !result.volume.supportsForkReplacement {
                    status += " Sector tags present; image edits are disabled to preserve tag metadata."
                }
                if result.legacyRepair {
                    status += " Repaired legacy MacFloppy header metadata in memory. Use Save As to test a repaired copy; the original file is unchanged."
                }
                if result.catalogRepair {
                    status += " Catalog leaf offsets repaired in memory; use Save As to create a separate copy. File contents have not been verified."
                }
                status += " \(icons.count) icon previews."
                if !iconDiagnostics.isEmpty {
                    status += " \(iconDiagnostics.count) icon warnings; select a file for details."
                }
            } catch {
                self.error = "Could not open \(url.lastPathComponent): \(error)"
                status = "Could not open \(url.lastPathComponent)."
            }
            busy = false
        }
    }

    func createBlankImage() {
        guard !busy else { return }
        guard confirmDiscardChanges() else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Untitled.img"
        panel.message = "Create a NEW blank, nonbootable classic-HFS image. Existing files are never overwritten."
        let nameField = NSTextField(string: "Untitled")
        nameField.placeholderString = "Classic HFS volume name"
        nameField.setAccessibilityLabel("Classic HFS volume name")
        nameField.frame = NSRect(x: 0, y: 38, width: 280, height: 24)
        let capacityPicker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 280, height: 26), pullsDown: false)
        capacityPicker.addItems(withTitles: ["1.44 MB (1,474,560 bytes)", "800K (819,200 bytes)"])
        capacityPicker.setAccessibilityLabel("Image capacity")
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 65))
        accessory.addSubview(nameField)
        accessory.addSubview(capacityPicker)
        panel.accessoryView = accessory
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let name = nameField.stringValue
        let capacity: HFSFloppyCapacity = capacityPicker.indexOfSelectedItem == 1 ? .doubleDensity800K : .highDensity1440K
        busy = true
        status = "Creating and verifying a blank classic-HFS image..."
        Task {
            do {
                let result = try await Task.detached {
                    let image = try HFSVolume.blankFloppyImage(name: name, capacity: capacity)
                    try MediaIO.create(image, at: destination)
                    guard try MediaIO.readImage(destination) == image else {
                        throw MediaError.message("Saved image read-back failed; inspect the new output before using it.")
                    }
                    let volume = try HFSVolume(data: image)
                    return (volume: volume, catalog: ImageIconCatalog(volume: volume), image: image)
                }.value
                volume = result.volume
                source = destination
                selection = 2
                imageData = result.image
                savedImageData = result.image
                hasUnsavedChanges = false
                requiresSaveAs = false
                documentID = UUID()
                loadIcons(result.catalog)
                status = "Created and opened \(destination.lastPathComponent), a blank \(capacity == .doubleDensity800K ? "800K" : "1.44 MB") classic-HFS image."
            } catch {
                self.error = String(describing: error)
                status = "Blank image creation failed."
            }
            busy = false
        }
    }

    func chooseFilesToInsert() {
        guard canInsertFiles else { return }
        guard selectedIDs.count <= 1 else {
            error = "Select one destination folder, or clear the selection to add items at the disk root."
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = true
        panel.message = "Choose files or folders to add to \(insertionDirectory?.name ?? "the selected folder"). Changes stay in memory until saved."
        guard panel.runModal() == .OK else { return }
        insertFiles(panel.urls)
    }

    @discardableResult
    func insertFiles(_ urls: [URL], directoryID: UInt32? = nil) -> Bool {
        guard canInsertFiles, let volume, !urls.isEmpty else { return false }
        let targetID = directoryID ?? insertionDirectory?.id
        guard let directory = volume.entries.first(where: { $0.id == targetID && $0.isDirectory }) else {
            error = "Choose a destination folder."
            return false
        }
        guard urls.allSatisfy(\.isFileURL) else {
            error = "Only local files and folders can be imported."
            return false
        }
        busy = true
        status = "Importing files, folders and Finder metadata and verifying edits in memory..."
        Task {
            do {
                let result = try await Task.detached {
                    let image = try HFSImport.addingItems(urls, to: volume, directoryID: directory.id)
                    let copy = try HFSVolume(data: image)
                    return (volume: copy, catalog: ImageIconCatalog(volume: copy), image: image)
                }.value
                self.volume = result.volume
                imageData = result.image
                hasUnsavedChanges = true
                selection = directory.id
                loadIcons(result.catalog)
                status = "Added \(urls.count) items to \(directory.name) in memory. Save updates the opened image; Save As creates a copy."
                if !iconDiagnostics.isEmpty {
                    status += " \(iconDiagnostics.count) icon warnings; select a file for details."
                }
            } catch {
                self.error = String(describing: error)
                status = "Insertion failed. Original image and imported source files are unchanged."
            }
            busy = false
        }
        return true
    }

    func saveImage(asCopy: Bool = false) {
        guard !busy, let imageData, let source, let savedImageData else { return }
        guard asCopy || !requiresSaveAs else {
            error = "Use Save As to preserve the original damaged image."
            return
        }
        let destination: URL
        if asCopy {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = volume?.imageFormat == .diskCopy42 ? "Modified.image" : "Modified.img"
            panel.message = "Save current contents to a NEW image. Existing files are refused."
            guard panel.runModal() == .OK, let url = panel.url else { return }
            destination = url
        } else {
            guard hasUnsavedChanges else { return }
            let alert = NSAlert()
            alert.messageText = "Save changes to \(source.lastPathComponent)?"
            alert.informativeText = "This replaces the opened image with the verified edited contents. Use Save As to preserve the original. Do not modify the image in another app while saving."
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            destination = source
        }
        busy = true
        status = "Saving and verifying image..."
        Task {
            do {
                try await Task.detached {
                    if asCopy { try HFSImageSave.saveCopy(imageData, to: destination) }
                    else { try HFSImageSave.save(imageData, to: destination, replacing: savedImageData) }
                }.value
                self.source = destination
                self.savedImageData = imageData
                hasUnsavedChanges = false
                requiresSaveAs = false
                status = "Saved and verified \(destination.lastPathComponent)."
            } catch {
                self.error = String(describing: error)
                status = "Save failed. Pending edits remain in memory."
            }
            busy = false
        }
    }

    func renameItem(_ id: UInt32) {
        guard canInsertFiles, let item = volume?.entries.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = "Rename \(item.name)"
        alert.informativeText = "Names must fit 31 Mac Roman bytes. The change stays in memory until saved."
        let field = NSTextField(string: item.name)
        field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        changeItem(id, name: field.stringValue)
    }

    func chooseMoveDestination(_ id: UInt32) {
        guard canInsertFiles, let volume else { return }
        let alert = NSAlert()
        alert.messageText = "Move item to folder"
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 340, height: 26), pullsDown: false)
        let folders = volume.entries.filter(\.isDirectory)
        for folder in folders {
            var components = [folder.name]
            var parent = folder.parentID
            while parent != 1 {
                guard let ancestor = volume.entries.first(where: { $0.id == parent }) else { break }
                components.insert(ancestor.name, at: 0)
                parent = ancestor.parentID
            }
            popup.addItem(withTitle: folder.id == 2 ? "\(folder.name) (disk root)" : components.joined(separator: " / "))
        }
        popup.addItem(withTitle: "New folder...")
        alert.accessoryView = popup
        alert.addButton(withTitle: "Move")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn, popup.indexOfSelectedItem >= 0 else { return }
        if popup.indexOfSelectedItem == folders.count {
            createFolder(movingItem: id)
            return
        }
        changeItem(id, parentID: folders[popup.indexOfSelectedItem].id)
    }

    func createFolder(parentID: UInt32? = nil, movingItem: UInt32? = nil) {
        guard canInsertFiles, let volume else { return }
        let alert = NSAlert()
        alert.messageText = movingItem == nil ? "New folder" : "Create a folder and move the item into it"
        alert.informativeText = "Choose a parent folder and a name (up to 31 Mac Roman bytes). Changes stay in memory until saved."
        let field = NSTextField(string: "New Folder")
        field.frame = NSRect(x: 0, y: 38, width: 340, height: 24)
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 340, height: 26), pullsDown: false)
        let folders = volume.entries.filter(\.isDirectory)
        for folder in folders {
            var parts = [folder.name]
            var ancestor = folder.parentID
            while ancestor != 1 {
                guard let parent = volume.entries.first(where: { $0.id == ancestor }) else { break }
                parts.insert(parent.name, at: 0)
                ancestor = parent.parentID
            }
            popup.addItem(withTitle: folder.id == 2 ? "\(folder.name) (disk root)" : parts.joined(separator: " / "))
        }
        if let index = folders.firstIndex(where: { $0.id == (parentID ?? insertionDirectory?.id ?? 2) }) {
            popup.selectItem(at: index)
        }
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 65))
        accessory.addSubview(field)
        accessory.addSubview(popup)
        alert.accessoryView = accessory
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn, popup.indexOfSelectedItem >= 0 else { return }
        let parent = folders[popup.indexOfSelectedItem].id
        let name = field.stringValue
        busy = true
        Task {
            do {
                let result = try await Task.detached {
                    let folderImage = try volume.addingFolder(name: name, to: parent)
                    let folderVolume = try HFSVolume(data: folderImage)
                    guard let folder = folderVolume.entries.first(where: { candidate in
                        !volume.entries.contains(where: { $0.id == candidate.id })
                    }) else { throw MediaError.message("New folder missing after creation.") }
                    let image: Data
                    if let movingItem {
                        image = try folderVolume.changingItem(id: movingItem, parentID: folder.id)
                    } else { image = folderImage }
                    let copy = try HFSVolume(data: image)
                    return (image: image, volume: copy, catalog: ImageIconCatalog(volume: copy), folderID: folder.id)
                }.value
                self.volume = result.volume
                imageData = result.image
                hasUnsavedChanges = true
                selection = result.folderID
                loadIcons(result.catalog)
                status = "Created folder in memory. Use Save or Save As to keep the changes."
            } catch { self.error = String(describing: error) }
            busy = false
        }
    }

    func changeItem(_ id: UInt32, name: String? = nil, parentID: UInt32? = nil) {
        guard canInsertFiles, let volume else { return }
        busy = true
        Task {
            do {
                let result = try await Task.detached {
                    let image = try volume.changingItem(id: id, name: name, parentID: parentID)
                    let copy = try HFSVolume(data: image)
                    return (image: image, volume: copy, catalog: ImageIconCatalog(volume: copy))
                }.value
                if result.image != imageData {
                    self.volume = result.volume
                    imageData = result.image
                    hasUnsavedChanges = true
                    selection = id
                    loadIcons(result.catalog)
                    status = "Item updated in memory. Use Save or Save As to keep the changes."
                }

            } catch { self.error = String(describing: error) }
            busy = false
        }
    }

    func moveItems(_ ids: [UInt32], to destination: UInt32) {
        guard canInsertFiles, let volume, !ids.isEmpty else { return }
        busy = true
        Task {
            do {
                let result = try await Task.detached {
                    let selected = Set(ids)
                    guard selected.count == ids.count, !selected.contains(2) else {
                        throw MediaError.message("Invalid selection for moving.")
                    }
                    var current = volume
                    var image: Data?
                    for id in ids {
                        let item = try volume.entry(id: id)
                        var parent = item.parentID
                        var covered = false
                        while parent != 2 {
                            if selected.contains(parent) { covered = true; break }
                            parent = try volume.entry(id: parent).parentID
                        }
                        if covered { continue }
                        let next = try current.changingItem(id: id, parentID: destination)
                        current = try HFSVolume(data: next)
                        image = next
                    }
                    guard let image else { throw MediaError.message("No items were moved.") }
                    return (image, current, ImageIconCatalog(volume: current))
                }.value
                if result.0 != imageData {
                    self.volume = result.1
                    imageData = result.0
                    hasUnsavedChanges = true
                    selection = ids.first
                    selectedIDs = Set(ids)
                    loadIcons(result.2)
                    status = "Items moved in memory. Use Save or Save As to keep the changes."
                }
            } catch { self.error = String(describing: error) }
            busy = false
        }
    }

    func deleteSelection() {
        guard canInsertFiles, let volume, !selectedIDs.isEmpty else { return }
        let ids = selectedIDs.sorted()
        let items: [HFSEntry]
        do {
            items = try ids.map { try volume.entry(id: $0) }
            guard !ids.contains(2) else { throw MediaError.message("The disk root cannot be deleted.") }
        } catch {
            self.error = String(describing: error)
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = items.count == 1 ? "Delete \(items[0].name)?" : "Delete \(items.count) selected items?"
        alert.informativeText = "Selected folders and everything inside them will be deleted, including both file forks. Changes remain in memory until saved."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        deleteItems(ids)
    }

    func deleteItems(_ ids: [UInt32]) {
        guard canInsertFiles, let volume, !ids.isEmpty else { return }
        busy = true
        Task {
            do {
                let result = try await Task.detached {
                    let image = try volume.deletingItems(ids: ids)
                    let copy = try HFSVolume(data: image)
                    return (image: image, volume: copy, catalog: ImageIconCatalog(volume: copy))
                }.value
                self.volume = result.volume
                imageData = result.image
                hasUnsavedChanges = true
                selection = nil
                loadIcons(result.catalog)
                status = "Deleted \(ids.count) selected items in memory. Use Save or Save As to keep the change."
            } catch { self.error = String(describing: error) }
            busy = false
        }
    }

    func receiveDrop(_ providers: [NSItemProvider], into directoryID: UInt32) -> Bool {
        guard canInsertFiles, !providers.isEmpty else { return false }
        let identity = documentID
        busy = true
        Task {
            do {
                if providers.contains(where: { $0.hasItemConformingToTypeIdentifier(ImageDragPayload.type) }) {
                    guard providers.allSatisfy({ $0.hasItemConformingToTypeIdentifier(ImageDragPayload.type) }) else {
                        throw MediaError.message("Cannot mix image items and Finder files in one drop.")
                    }
                    var payloads: [ImageDragPayload] = []
                    var totalBytes = 0
                    for provider in providers {
                        let data = try await dropData(provider, type: ImageDragPayload.type)
                        totalBytes += data.count
                        guard totalBytes <= 2 * HFSVolume.maximumImageSize else {
                            throw MediaError.message("Dragged items exceed the supported size.")
                        }
                        payloads.append(try ImageDragPayload.decode(data))
                    }
                    guard identity == documentID else {
                        throw MediaError.message("The opened image changed during the drop.")
                    }
                    busy = false
                    try receiveImagePayloads(payloads, into: directoryID)
                } else {
                    var urls: [URL] = []
                    for provider in providers {
                        let data = try await dropData(provider, type: UTType.fileURL.identifier)
                        guard let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else {
                            throw MediaError.message("Drop must contain local file URLs.")
                        }
                        urls.append(url)
                    }
                    guard identity == documentID else { throw MediaError.message("Opened image changed during drop.") }
                    busy = false
                    insertFiles(urls, directoryID: directoryID)
                }
            } catch {
                busy = false
                self.error = String(describing: error)
            }
        }
        return true
    }

    private func dropData(_ provider: NSItemProvider, type: String) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: type) { data, error in
                if let error { continuation.resume(throwing: error) }
                else if let data { continuation.resume(returning: data) }
                else { continuation.resume(throwing: MediaError.message("Drag item supplied no data.")) }
            }
        }
    }

    func exportFiles() {
        guard let volume else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = volume.volumeName
        panel.message = "Choose a NEW folder. Data forks, resource forks, FinderInfo and dates are preserved."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true
        Task {
            do {
                try await Task.detached { try HFSExport.export(volume, to: url) }.value
                status = "Exported to \(url.path)"
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch { self.error = String(describing: error) }
            busy = false
        }
    }

    func replaceFork(_ fork: HFSFork) {
        guard canInsertFiles, let volume, let selection else { return }
        let input = NSOpenPanel()
        input.message = "Choose a replacement with EXACTLY the existing fork's byte length."
        guard input.runModal() == .OK, let replacement = input.url else { return }
        busy = true
        Task {
            do {
                let result = try await Task.detached {
                    let bytes = try MediaIO.readFile(replacement)
                    let image = try volume.replacingFork(id: selection, fork: fork, with: bytes)
                    let copy = try HFSVolume(data: image)
                    return (volume: copy, image: image, catalog: ImageIconCatalog(volume: copy))
                }.value
                self.volume = result.volume
                imageData = result.image
                hasUnsavedChanges = true
                loadIcons(result.catalog)
                status = "Replaced fork in memory. Use Save or Save As to keep the changes."
            } catch { self.error = String(describing: error) }
            busy = false
        }
    }
}

@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    private var models: [ObjectIdentifier: WeakModel] = [:]
    private var pendingURLs: [URL] = []
    private var openImageWindow: ((ImageWindowRequest) -> Void)?

    func application(_ application: NSApplication, open urls: [URL]) {
        pendingURLs.append(contentsOf: urls)
        flushOpenRequests()
    }

    func installOpenHandler(_ handler: @escaping (ImageWindowRequest) -> Void) {
        openImageWindow = handler
        flushOpenRequests()
    }

    private func flushOpenRequests() {
        guard let openImageWindow else { return }
        let urls = pendingURLs
        pendingURLs.removeAll()
        for url in urls { openImageWindow(ImageWindowRequest(url: url)) }
    }

    func register(_ model: Model) {
        models[ObjectIdentifier(model)] = WeakModel(model)
    }

    func unregister(_ model: Model) {
        models.removeValue(forKey: ObjectIdentifier(model))
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let openModels = models.values.compactMap(\.value)
        if openModels.contains(where: \.busy) {
            showBusyAlert()
            return .terminateCancel
        }
        return openModels.allSatisfy { $0.confirmDiscardChanges() } ? .terminateNow : .terminateCancel
    }
}

struct ImageWindowRequest: Codable, Hashable {
    let id: UUID
    let url: URL

    init(url: URL) {
        id = UUID()
        self.url = url
    }
}

@MainActor
private final class WeakModel {
    weak var value: Model?
    init(_ value: Model) { self.value = value }
}

@MainActor
func showBusyAlert() {
    let alert = NSAlert()
    alert.messageText = "Wait for the current operation to finish."
    alert.addButton(withTitle: "Keep MacFloppy open")
    alert.runModal()
}

@main
struct MacFloppyApp: App {
    @NSApplicationDelegateAdaptor(ApplicationDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup(id: "image", for: ImageWindowRequest.self) { request in
            ImageWindow(appDelegate: appDelegate, request: request.wrappedValue)
        }
        .commands { ImageCommands() }
    }
}

private struct ImageWindow: View {
    @StateObject private var model = Model()
    @State private var rootTargeted = false
    @State private var openedRequest = false
    @Environment(\.openWindow) private var openWindow
    let appDelegate: ApplicationDelegate
    let request: ImageWindowRequest?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button("New blank image...", action: model.createBlankImage)
                    Button("Open HFS image...", action: model.openImage)
                    Button("Export files...", action: model.exportFiles).disabled(model.volume == nil)
                    Button("Add files or folders...", action: model.chooseFilesToInsert).disabled(!model.canInsertFiles)
                    if model.busy { ProgressView().controlSize(.small) }
                    Spacer()
                    Text(model.hasUnsavedChanges ? "UNSAVED CHANGES" : "NO PENDING CHANGES").font(.caption).foregroundStyle(.secondary)
                }
                ScrollView(.horizontal) {
                  HStack {
                    Button("Save") { model.saveImage() }.disabled(!model.canSave)
                    Button("Save As...") { model.saveImage(asCopy: true) }
                        .disabled(model.busy || model.volume == nil)
                    Button("New folder...") { model.createFolder() }.disabled(!model.canInsertFiles)
                    Button("Copy") { model.copySelection() }.disabled(model.selectedIDs.isEmpty)
                    Button("Paste") { model.pasteItems() }.disabled(!model.canInsertFiles)
                    Group {
                        Button("Replace data fork...") { model.replaceFork(.data) }
                        Button("Replace resource fork...") { model.replaceFork(.resource) }
                    }
                    .disabled(!model.canInsertFiles || model.selectedIDs.count != 1
                              || model.volume?.entries.first(where: { $0.id == model.selection })?.isDirectory != false)
                    if let id = model.selection, id != 2, model.selectedIDs.count == 1 {
                        Button("Rename...") { model.renameItem(id) }.disabled(!model.canInsertFiles)
                        Button("Move to folder...") { model.chooseMoveDestination(id) }.disabled(!model.canInsertFiles)
                    }
                    if !model.selectedIDs.isEmpty {
                        Button("Delete...") { model.deleteSelection() }.disabled(!model.canInsertFiles)
                    }
                  }
                }
                .scrollIndicators(.hidden)
                if let volume = model.volume {
                    Text(volume.volumeName).font(.title2)
                    Text("\(volume.totalAllocationBlocks) allocation blocks; \(volume.freeAllocationBlocks) free. IDs identify files unambiguously.")
                        .font(.caption).foregroundStyle(.secondary)
                    ImageOutline(model: model, volume: volume)
                    if let directory = model.insertionDirectory {
                        Text("Shift-click selects a range; Option-click selects individual items. Drops between windows copy items; drags within this window move them. Selected destination: \(directory.name). Edits stay in memory until saved.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let entry = volume.entries.first(where: { $0.id == model.selection }) {
                        HStack {
                            if let icon = model.icons[entry.id] {
                                Image(nsImage: icon).resizable().interpolation(.none).scaledToFit()
                                    .frame(width: 64, height: 64)
                            }
                            Text(model.thumbnailIDs.contains(entry.id) ? "Image thumbnail for \(entry.name)."
                                : model.iconDiagnostics[entry.id] ?? (model.icons[entry.id] == nil
                                ? "No supported icon or image preview for \(entry.name). Generic icons are used."
                                : "Original resource-fork icon for \(entry.name)."))
                                .font(.caption).textSelection(.enabled)
                        }
                    }
                } else {
                    ContentUnavailableView("Classic Macintosh floppy images", systemImage: "externaldrive",
                                           description: Text("USB floppy drives support 1.44 MB MFM media, not Mac 400K/800K GCR disks. FAT12 PC disks normally mount natively."))
                }
                Text(model.status).font(.callout).textSelection(.enabled)
                Text("Supported image files use a thumbnail of their data fork; other files use original classic icons when available. Previews do not modify either fork or assign Finder custom icons. Type and creator are original four-character codes.")
                    .font(.caption).foregroundStyle(.secondary)
                if model.volume == nil { Spacer(minLength: 0) }
            }
            .padding(20)
            .contentShape(Rectangle())
            .background(rootTargeted && model.canInsertFiles ? Color.accentColor.opacity(0.08) : Color.clear)
            .onDrop(of: [ImageDragPayload.type, UTType.fileURL.identifier], isTargeted: $rootTargeted) { providers in
                model.receiveDrop(providers, into: 2)
            }
            .frame(minWidth: 1040, maxWidth: .infinity, minHeight: 540, maxHeight: .infinity, alignment: .topLeading)
            .disabled(model.busy)
            .background(WindowLifecycle(model: model, appDelegate: appDelegate))
            .focusedSceneObject(model)
            .onAppear {
                appDelegate.installOpenHandler { request in openWindow(id: "image", value: request) }
                if !openedRequest, let request {
                    openedRequest = true
                    model.openImage(at: request.url)
                }
            }
            .navigationTitle(model.source?.lastPathComponent ?? "MacFloppy")
            .alert("MacFloppy", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
                Button("OK") { model.error = nil }
            } message: { Text(model.error ?? "") }
    }
}

private struct ImageCommands: Commands {
    @FocusedObject private var model: Model?
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
            CommandGroup(replacing: .newItem) {
                Button("New...") { openWindow(id: "image") }.keyboardShortcut("n")
                Button("New blank image...") { model?.createBlankImage() }
                    .disabled(model == nil || model?.busy == true)
                Button("Open HFS image...") { model?.openImage() }.keyboardShortcut("o")
                    .disabled(model == nil || model?.busy == true)
            }
            CommandGroup(after: .newItem) {
                Button("Add files or folders...") { model?.chooseFilesToInsert() }
                    .disabled(model?.canInsertFiles != true)
            }
            CommandGroup(replacing: .saveItem) {
                Button("Save") { model?.saveImage() }.keyboardShortcut("s").disabled(model?.canSave != true)
                Button("Save As...") { model?.saveImage(asCopy: true) }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                    .disabled(model == nil || model?.busy == true || model?.volume == nil)
            }
            CommandGroup(after: .pasteboard) {
                Button("Delete...") { model?.deleteSelection() }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(model?.canInsertFiles != true || model?.selectedIDs.isEmpty != false)
            }
    }
}

