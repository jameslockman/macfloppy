import SwiftUI
import AppKit
import HFSCore
import FloppyIO
import UniformTypeIdentifiers
@preconcurrency import ServiceManagement

private struct PreparedImage: Sendable {
    let volume: HFSVolume
    let catalog: ImageIconCatalog
    let image: Data
    let saved: Data
    let legacyRepair: Bool
    let catalogRepair: Bool
}

private enum OpenedImage: Sendable {
    case macintosh(PreparedImage)
    case readOnly(any ReadOnlyDiskVolume, Data)
    case unrecognized(DiskImageInspection)
}

private enum PhysicalWriteBackup {
    case file(URL)
    case skip

    var url: URL? {
        if case .file(let url) = self { return url }
        return nil
    }

    @MainActor
    static func choose(response: NSApplication.ModalResponse, filename: String) -> Self? {
        if response == .alertThirdButtonReturn {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Write without a backup?"
            alert.informativeText = "The original floppy contents will be lost. A failed write may leave the disk partially written, with no backup to restore. Read checks and write verification still apply."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Write Without Backup")
            return alert.runModal() == .alertSecondButtonReturn ? .skip : nil
        }
        guard response == .alertFirstButtonReturn else { return nil }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = filename
        panel.message = "Save the original floppy to a NEW backup on your Mac, not on the floppy."
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return .file(url)
    }
}

@MainActor
final class Model: ObservableObject {
    @Published var volume: HFSVolume?
    @Published var readOnlyVolume: (any ReadOnlyDiskVolume)?
    @Published var lisaDesktopVolume: LisaDesktopVolume?
    @Published var showsLisaDesktop = true {
        didSet {
            if oldValue != showsLisaDesktop { selectedReadOnlyIDs = [] }
        }
    }
    @Published var unrecognizedImage: DiskImageInspection?
    @Published var selectedReadOnlyIDs: Set<Int> = []
    var displayedReadOnlyVolume: (any ReadOnlyDiskVolume)? {
        if showsLisaDesktop, let lisaDesktopVolume { return lisaDesktopVolume }
        return readOnlyVolume
    }
    var canExportReadOnlySelection: Bool {
        guard let disk = displayedReadOnlyVolume, !selectedReadOnlyIDs.isEmpty else { return false }
        let available = Set(disk.entries.filter(\.isExtractable).map(\.id))
        return selectedReadOnlyIDs.isSubset(of: available)
    }
    @Published var source: URL?
    @Published var selection: UInt32? {
        didSet { selectedIDs = selection.flatMap { $0 == 2 ? nil : $0 }.map { [$0] } ?? [] }
    }
    @Published var selectedIDs: Set<UInt32> = []
    @Published var busy = false
    @Published var error: String?
    @Published var status = "Open an HFS, MFS, Pascal or supported Lisa OS image to inspect or export it."
    @Published var icons: [UInt32: NSImage] = [:]
    @Published var thumbnailIDs: Set<UInt32> = []
    @Published var iconDiagnostics: [UInt32: String] = [:]
    @Published var hasUnsavedChanges = false
    private var imageData: Data?
    var lisaImageData: Data? { readOnlyVolume is LisaVolume ? imageData : nil }
    private var savedImageData: Data?
    private var requiresSaveAs = false
    private(set) var documentID = UUID()
    var physicalAccessFactory: () throws -> any PhysicalFloppyAccess = { try PhysicalFloppyClient() }
    private(set) var physicalDisk: PhysicalDisk?
    private var physicalDeviceBeingRead: String?
    private var removedWhileReading = false
    struct PhysicalDisk {
        let device: String
        let token: String
        let access: any PhysicalFloppyAccess
        var present = true
    }
    var presentNewImagePanel: (NSSavePanel, @escaping (NSApplication.ModalResponse, URL?) -> Void) -> Void = {
        panel, completion in panel.begin { response in completion(response, panel.url) }
    }
    var confirmCatalogRepair: () -> Bool = {
        let alert = NSAlert()
        alert.messageText = "Open a repaired copy in memory?"
        alert.informativeText = "Damaged catalog leaf offsets can be reconstructed and the resulting image passes structural checks. This cannot verify file contents or recover other damage. Keep the original and test a separate copy. Save As is required."
        alert.addButton(withTitle: "Open Repaired Copy")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
    var showRecoveryWarnings: ([String]) -> Void = { warnings in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Opened damaged image read-only"
        alert.informativeText = "The following items or regions could not be verified and may be hidden. Other file contents are not guaranteed intact. Export accessible files to a separate location; edits and saving are disabled.\n\n" + warnings.joined(separator: "\n")
        alert.addButton(withTitle: "Continue")
        alert.runModal()
    }
    var showReadOnlyWarnings: ([String]) -> Void = { warnings in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Some Lisa objects are not displayed"
        alert.informativeText = warnings.joined(separator: "\n")
        alert.addButton(withTitle: "Continue")
        alert.runModal()
    }

    private var canSaveLisaImage: Bool {
        guard let lisa = readOnlyVolume as? LisaVolume else { return false }
        return [2, 3].contains(lisa.version) && lisaDesktopVolume != nil
    }

    private var canSavePascalImage: Bool {
        guard let pascal = readOnlyVolume as? PascalVolume else { return false }
        return pascal.supportsEditing && imageData != nil
    }

    var lisaEditingStatusDescription: String {
        canSaveLisaImage ? "document editing supported" : "read-only"
    }

    var canEditPascalFiles: Bool {
        !busy && physicalDisk == nil && canSavePascalImage
    }

    var canEditLisaDesktop: Bool {
        !busy && physicalDisk == nil && showsLisaDesktop && canSaveLisaImage && imageData != nil
    }

    var canCreateLisaDeserializedCopy: Bool {
        !busy && physicalDisk == nil && lisaImageData.map(LisaApplicationDiskDeserializer.canDeserialize) == true
    }

    var canSave: Bool {
        !busy && hasUnsavedChanges && source != nil && !requiresSaveAs
            && (volume?.recoveryWarnings.isEmpty == true || canSaveLisaImage || canSavePascalImage)
            && physicalDisk?.present != false
    }

    var canSaveAs: Bool {
        !busy && imageData != nil &&
            (volume?.recoveryWarnings.isEmpty == true || canSaveLisaImage || canSavePascalImage)
    }

    var canCopySelection: Bool {
        if volume != nil { return !busy && !selectedIDs.isEmpty }
        if readOnlyVolume is PascalVolume { return !busy && !selectedReadOnlyIDs.isEmpty }
        return canDeleteSelection
    }

    var canDeleteSelection: Bool {
        if canInsertFiles { return !selectedIDs.isEmpty }
        guard canEditLisaDesktop, let desktop = lisaDesktopVolume,
              !selectedReadOnlyIDs.isEmpty else { return false }
        return selectedReadOnlyIDs.allSatisfy {
            guard let icon = desktop.icons[$0], case .document = icon else { return false }
            return true
        }
    }

    var canWriteToFloppy: Bool {
        !busy && volume?.fileSystem == .hfs && volume?.supportsForkReplacement == true
            && volume?.cleanlyUnmounted == true && volume?.sectorData.count == MediaIO.floppySize
            && imageData != nil && !requiresSaveAs
    }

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
        canEditPascalFiles || (!busy && ((volume?.cleanlyUnmounted == true && volume?.supportsForkReplacement == true)
                  || volume?.supportsMFSForkReplacement == true))
    }
    var canEditFolders: Bool { canInsertFiles && volume != nil }
    var canCreateFolders: Bool { canInsertFiles && volume != nil }
    var canReplaceFork: Bool {
        !busy && volume != nil && (canInsertFiles || volume?.supportsMFSForkReplacement == true)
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
            let image = ClassicIconImage.isFamily(data) ? ClassicIconImage.decode(data) : NSImage(data: data)
            if let image, image.isValid {
                icons[id] = image
            } else {
                iconDiagnostics[id] = "Could not decode the recovered icon."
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
        panel.message = "Choose an HFS, MFS, Pascal or supported Lisa OS disk image."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openImage(at: url)
    }

    func openPhysicalDisk(_ device: String) {
        guard !busy, physicalDisk?.device != device || physicalDisk?.present != true else { return }
        physicalDeviceBeingRead = device
        removedWhileReading = false
        busy = true
        status = "Reading \(device) into memory..."
        Task {
            do {
                let access = try physicalAccessFactory()
                let snapshot = try await access.capture(device: device)
                physicalDisk = PhysicalDisk(device: device, token: snapshot.token, access: access,
                                            present: !removedWhileReading)
                physicalDeviceBeingRead = nil
                busy = false
                openImage(at: URL(fileURLWithPath: device), capturedImage: snapshot.image)
            } catch {
                physicalDeviceBeingRead = nil
                busy = false
                self.error = "Could not read \(device): \(error)"
                status = "Physical floppy read failed. Check helper approval and that the floppy is unmounted."
            }
        }
    }

    func physicalDiskRemoved(_ device: String) {
        if physicalDeviceBeingRead == device { removedWhileReading = true }
        guard physicalDisk?.device == device else { return }
        physicalDisk?.present = false
        status = "Floppy removed. Contents remain in memory; use Save As to create an image."
    }

    func openImage(at url: URL, capturedImage: Data? = nil) {
        guard !busy else { return }
        if capturedImage == nil { physicalDisk = nil }
        busy = true
        status = "Opening \(url.lastPathComponent)..."
        Task {
            do {
                let opened = try await Task.detached { () -> OpenedImage in
                    let image = try capturedImage ?? MediaIO.readImage(url)
                    let inspection = try DiskImageInspection(data: image)
                    if LisaVolume.recognizes(image) { return .readOnly(try LisaVolume(data: image), image) }
                    if PascalVolume.recognizes(image) { return .readOnly(try PascalVolume(data: image), image) }
                    if !inspection.hasMacintoshSignature { return .unrecognized(inspection) }
                    let original: HFSVolume
                    do {
                        original = try HFSVolume(data: image)
                    } catch let HFSError.invalid(reason)
                        where reason == "invalid first record offset" || reason == "invalid leaf record boundaries" {
                        do {
                            let repaired = try HFSVolume.repairingCatalogLeafOffsets(in: image)
                            let volume = try HFSVolume(data: repaired)
                            return .macintosh(PreparedImage(volume: volume, catalog: ImageIconCatalog(volume: volume),
                                                 image: repaired, saved: image, legacyRepair: false, catalogRepair: true))
                        } catch {
                            throw MediaError.message("""
                                B-tree record boundaries are damaged. Offset repair refused:

                                \(error)

                                An emulator may mount the disk without checking every catalog record, or tolerate damage until the affected file is accessed. Mounting alone does not establish that all files are intact. MacFloppy validates every file's fork mapping before opening the image and will not guess missing metadata.

                                The original is unchanged. Keep it as-is; try exporting accessible files from the emulator to a new disk, or obtain a clean copy.
                                """)
                        }
                    } catch {
                        let recovered = try HFSVolume(data: image, recovering: true)
                        guard !recovered.recoveryWarnings.isEmpty else { throw error }
                        return .macintosh(PreparedImage(volume: recovered, catalog: ImageIconCatalog(volume: recovered),
                                             image: image, saved: image, legacyRepair: false, catalogRepair: false))
                    }
                    let repaired = try original.repairingLegacyBlankImageMetadata()
                    let volume = try repaired.map { try HFSVolume(data: $0) } ?? original
                    return .macintosh(PreparedImage(volume: volume, catalog: ImageIconCatalog(volume: volume),
                                         image: repaired ?? image, saved: image,
                                         legacyRepair: repaired != nil, catalogRepair: false))
                }.value
                guard case .macintosh(let result) = opened else {
                    volume = nil
                    readOnlyVolume = nil
                    lisaDesktopVolume = nil
                    showsLisaDesktop = true
                    unrecognizedImage = nil
                    selectedReadOnlyIDs = []
                    source = url
                    selection = nil
                    selectedIDs = []
                    imageData = nil
                    savedImageData = nil
                    hasUnsavedChanges = false
                    requiresSaveAs = false
                    documentID = UUID()
                    icons = [:]
                    thumbnailIDs = []
                    iconDiagnostics = [:]
                    switch opened {
                    case .readOnly(let disk, let image):
                        readOnlyVolume = disk
                        status = "Opened \(disk.formatDescription) (read-only). Export preserves raw file bytes; the image remains unchanged."
                        var warnings = disk.warnings
                        if let lisa = disk as? LisaVolume {
                            imageData = image
                            savedImageData = image
                            do {
                                lisaDesktopVolume = try LisaDesktopVolume(volume: lisa)
                                if [2, 3].contains(lisa.version), lisaDesktopVolume != nil {
                                    status = "Opened Lisa OS \(lisa.version). Document editing is supported; edits remain in memory until saved."
                                }
                            } catch {
                                warnings.append("Office Desktop catalog could not be read; raw files remain available: \(error)")
                            }
                        } else if let pascal = disk as? PascalVolume, pascal.supportsEditing {
                            imageData = image
                            savedImageData = image
                            status = "Opened Pascal filesystem. File copy, paste and import are supported; edits remain in memory until saved."
                        } else if disk is PascalVolume {
                            status = "Opened Pascal filesystem (tagged image). It remains export-only because sector tags cannot be safely rebuilt."
                        }
                        if !warnings.isEmpty {
                            status += " \(warnings.joined(separator: " "))"
                            showReadOnlyWarnings(warnings)
                        }
                    case .unrecognized(let inspection):
                        unrecognizedImage = inspection
                        status = inspection.hasData
                            ? "This disk contains data, but no supported filesystem was recognized. There are no files to display."
                            : "The disk's sector data is blank; no filesystem was recognized."
                    case .macintosh:
                        break
                    }
                    busy = false
                    return
                }
                if result.catalogRepair && !confirmCatalogRepair() {
                    status = "Repair cancelled; the original image is unchanged."
                    busy = false
                    return
                }
                if !result.volume.recoveryWarnings.isEmpty { showRecoveryWarnings(result.volume.recoveryWarnings) }
                readOnlyVolume = nil
                lisaDesktopVolume = nil
                unrecognizedImage = nil
                selectedReadOnlyIDs = []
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
                if result.volume.fileSystem == .mfs {
                    status = "Opened MFS (\(result.volume.imageFormat.rawValue)): \(url.lastPathComponent). \(result.volume.supportsMFSForkReplacement ? "Files can be added or deleted; files and Finder folders can be moved or renamed." : "Sector tags present; editing is disabled.")"
                } else if !result.volume.supportsForkReplacement {
                    status += " Sector tags present; image edits are disabled to preserve tag metadata."
                }
                if result.legacyRepair {
                    status += " Repaired legacy MacFloppy header metadata in memory. Use Save As to test a repaired copy; the original file is unchanged."
                }
                if result.catalogRepair {
                    status += " Catalog leaf offsets repaired in memory; use Save As to create a separate copy. File contents have not been verified."
                }
                if !result.volume.recoveryWarnings.isEmpty {
                    status = "Damaged image opened read-only; \(result.volume.recoveryWarnings.count) recovery warnings. Some items are hidden; file contents are not verified."
                }
                status += " \(icons.count) icon previews."
                if capturedImage != nil {
                    status += " Physical snapshot: Save writes to the floppy with a backup; Save As creates an image."
                }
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

    func createBlankImage(importing urls: [URL] = []) {
        guard !busy else { return }
        guard confirmDiscardChanges() else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Untitled.img"
        panel.message = urls.isEmpty
            ? "Create a NEW blank, nonbootable disk image. Pascal volume names must be 1 to 7 Mac Roman characters. Existing files are never overwritten."
            : "Create a NEW nonbootable disk image. HFS/MFS accept dropped files and folders; Lisa OS accepts MacFloppy Lisa document packages. Pascal images must be created empty."
        let nameField = NSTextField(string: "Untitled")
        nameField.placeholderString = "Volume name"
        nameField.setAccessibilityLabel("Volume name")
        nameField.frame = NSRect(x: 0, y: 38, width: 280, height: 24)
        let capacityPicker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 280, height: 26), pullsDown: false)
        capacityPicker.addItems(withTitles: [
            "HFS - 1.44 MB", "HFS - 800K", "MFS - 400K", "MFS - 800K",
            "Lisa OS 2.0 - 400K", "Lisa OS 3.1 - 400K",
            "Pascal - 400K", "Pascal - 800K"
        ])
        capacityPicker.selectItem(at: 0)
        capacityPicker.setAccessibilityLabel("Image format and capacity")
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 65))
        accessory.addSubview(nameField)
        accessory.addSubview(capacityPicker)
        panel.accessoryView = accessory
        busy = true
        presentNewImagePanel(panel) { response, destination in
            self.busy = false
            guard response == .OK, let destination else { return }
            self.createImage(at: destination, name: nameField.stringValue,
                             format: capacityPicker.indexOfSelectedItem, importing: urls)
        }
    }

    func createImage(at destination: URL, name: String, format: Int = 0, importing urls: [URL] = []) {
        guard !busy else { return }
        error = nil
        busy = true
        status = "Creating and verifying a disk image..."
        Task {
            do {
                if format == 6 || format == 7 {
                    guard urls.isEmpty else {
                        throw PascalError.invalid("Pascal blank images cannot be created with imported files")
                    }
                    let capacity: PascalFloppyCapacity = format == 6 ? .singleSided400K : .doubleSided800K
                    let image = try await Task.detached {
                        try PascalVolume.blankImage(name: name, capacity: capacity)
                    }.value
                    try MediaIO.create(image, at: destination)
                    guard try MediaIO.readImage(destination) == image else {
                        throw MediaError.message("Saved image read-back failed; inspect the new output before using it.")
                    }
                    busy = false
                    openImage(at: destination)
                    return
                }
                if format == 4 || format == 5 {
                    let version: LisaBlankImageVersion = format == 4 ? .os2 : .os3
                    let image = try await Task.detached {
                        var image = try LisaBlankImage.make(version: version, name: name)
                        if !urls.isEmpty {
                            let snapshots = try Model.readLisaPackages(urls)
                            let volume = try LisaVolume(data: image)
                            guard let desktop = try LisaDesktopVolume(volume: volume),
                                  let diskEntryID = desktop.diskEntryID else {
                                throw LisaError.invalid("new Lisa image has no Office Desktop disk entry")
                            }
                            image = try LisaVolume.addingDesktopDocuments(
                                snapshots, to: image, parentEntryID: diskEntryID
                            )
                        }
                        return image
                    }.value
                    try MediaIO.create(image, at: destination)
                    guard try MediaIO.readImage(destination) == image else {
                        throw MediaError.message("Saved image read-back failed; inspect the new output before using it.")
                    }
                    busy = false
                    openImage(at: destination)
                    return
                }
                let result = try await Task.detached {
                    var image: Data
                    switch format {
                    case 1: image = try HFSVolume.blankFloppyImage(name: name, capacity: .doubleDensity800K)
                    case 2: image = try HFSVolume.blankMFSImage(name: name, capacity: .singleSided400K)
                    case 3: image = try HFSVolume.blankMFSImage(name: name, capacity: .doubleSided800K)
                    default: image = try HFSVolume.blankFloppyImage(name: name)
                    }
                    if !urls.isEmpty {
                        image = try HFSImport.addingItems(urls, to: HFSVolume(data: image))
                    }
                    let volume = try HFSVolume(data: image)
                    try MediaIO.create(image, at: destination)
                    guard try MediaIO.readImage(destination) == image else {
                        throw MediaError.message("Saved image read-back failed; inspect the new output before using it.")
                    }
                    return (volume: volume, catalog: ImageIconCatalog(volume: volume), image: image)
                }.value
                readOnlyVolume = nil
                lisaDesktopVolume = nil
                unrecognizedImage = nil
                selectedReadOnlyIDs = []
                volume = result.volume
                physicalDisk = nil
                source = destination
                selection = 2
                imageData = result.image
                savedImageData = result.image
                hasUnsavedChanges = false
                requiresSaveAs = false
                documentID = UUID()
                loadIcons(result.catalog)
                status = urls.isEmpty
                    ? "Created and opened \(destination.lastPathComponent), a blank \(result.volume.fileSystem.rawValue) image."
                    : "Created and opened \(destination.lastPathComponent) with \(urls.count) dropped items."
            } catch {
                self.error = String(describing: error)
                status = "Image creation failed."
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
        guard canInsertFiles, !urls.isEmpty else { return false }
        if volume == nil { return insertPascalFiles(urls) }
        guard let volume else { return false }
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
                    let staged = try HFSImport.addingItems(urls, to: volume, directoryID: directory.id)
                    let image = try HFSVolume(data: staged).synchronizingFinderDesktop(after: volume)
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

    @discardableResult
    private func insertPascalFiles(_ urls: [URL]) -> Bool {
        guard canEditPascalFiles, let pascal = readOnlyVolume as? PascalVolume else { return false }
        busy = true
        status = "Importing regular files into the Pascal directory..."
        Task {
            do {
                let result = try await Task.detached {
                    let files = try HFSImport.readFiles(urls)
                    guard files.allSatisfy({ $0.resourceFork.isEmpty }) else {
                        throw PascalError.invalid("Pascal files cannot contain a resource fork")
                    }
                    let items = files.map { PascalFileItem(name: $0.name, data: $0.dataFork) }
                    let image = try pascal.addingFiles(items)
                    return (image, try PascalVolume(data: image))
                }.value
                applyPascalImage(result.0, volume: result.1)
                status = "Added \(urls.count) files to the Pascal image in memory. Save or Save As to keep the change."
            } catch {
                self.error = String(describing: error)
                status = "Import failed. The image and source files are unchanged."
            }
            busy = false
        }
        return true
    }

    func saveImage(asCopy: Bool = false, to output: URL? = nil) {
        guard canSaveAs, let imageData, let source, let savedImageData else { return }
        guard asCopy || !requiresSaveAs else {
            error = "Use Save As to preserve the original damaged image."
            return
        }
        if !asCopy, physicalDisk != nil {
            guard canSave, let disk = physicalDisk else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Write changes to \(disk.device)?"
            alert.informativeText = "This overwrites the entire floppy. A backup is recommended. The disk must still match the original snapshot. Do not remove or swap it during saving."
            alert.addButton(withTitle: "Choose Backup and Save")
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Skip Backup...")
            guard let backup = PhysicalWriteBackup.choose(response: alert.runModal(), filename: "Floppy-before-save.img") else { return }
            savePhysicalDisk(backup: backup.url)
            return
        }
        let destination: URL
        if asCopy {
            if let output { destination = output }
            else {
                let panel = NSSavePanel()
                panel.nameFieldStringValue = (volume?.imageFormat == .diskCopy42
                    || readOnlyVolume is LisaVolume || readOnlyVolume is PascalVolume)
                    ? "Modified.image" : "Modified.img"
                panel.message = "Save current contents to a NEW image. Existing files are refused."
                guard panel.runModal() == .OK, let url = panel.url else { return }
                destination = url
            }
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
        let isLisa = canSaveLisaImage
        let isPascal = canSavePascalImage
        Task {
            do {
                try await Task.detached {
                    if isLisa {
                        if asCopy { try LisaImageSave.saveCopy(imageData, to: destination) }
                        else { try LisaImageSave.save(imageData, to: destination, replacing: savedImageData) }
                    } else if isPascal {
                        if asCopy { try PascalImageSave.saveCopy(imageData, to: destination) }
                        else { try PascalImageSave.save(imageData, to: destination, replacing: savedImageData) }
                    } else {
                        if asCopy { try HFSImageSave.saveCopy(imageData, to: destination) }
                        else { try HFSImageSave.save(imageData, to: destination, replacing: savedImageData) }
                    }
                }.value
                if physicalDisk == nil {
                    self.source = destination
                    self.savedImageData = imageData
                    hasUnsavedChanges = false
                    requiresSaveAs = false
                }
                status = "Saved and verified \(destination.lastPathComponent)."
            } catch {
                self.error = String(describing: error)
                status = "Save failed. Pending edits remain in memory."
            }
            busy = false
        }
    }

    func createLisaDeserializedCopy(to output: URL? = nil) {
        guard canCreateLisaDeserializedCopy, let image = lisaImageData else { return }
        let destination: URL
        if let output {
            destination = output
        } else {
            let panel = NSSavePanel()
            let baseName = source?.deletingPathExtension().lastPathComponent ?? "Lisa-application"
            panel.nameFieldStringValue = "\(baseName)-deserialized.dc42"
            panel.message = "Creates a new copy. The opened image remains unchanged; unknown serialization layouts are refused."
            guard panel.runModal() == .OK, let url = panel.url else { return }
            destination = url
        }

        busy = true
        status = "Creating and verifying deserialized Lisa application copy..."
        Task {
            do {
                let report = try await Task.detached {
                    try LisaImageSave.saveDeserializedCopy(image, to: destination)
                }.value
                let toolCount = report.toolRecordsCleared
                let toolDescription = "\(toolCount) Lisa tool record\(toolCount == 1 ? "" : "s")"
                let diskDescription = report.diskSerialCleared ? " and the Office System disk serial" : ""
                status = "Created \(destination.lastPathComponent), clearing \(toolDescription)\(diskDescription). The original image is unchanged."
            } catch {
                self.error = String(describing: error)
            }
            busy = false
        }
    }

    func savePhysicalDisk(backup: URL?) {
        guard canSave, let disk = physicalDisk, let imageData, let original = savedImageData else { return }
        busy = true
        let backupDescription = backup.map { "Original backup: \($0.path)" } ?? "No backup was created (explicitly skipped)."
        status = backup == nil ? "Writing and verifying \(disk.device) without a backup..." : "Backing up, writing and verifying \(disk.device)..."
        Task {
            do {
                try await writePhysicalContents(imageData, disk: disk, original: original, backup: backup)
                savedImageData = imageData
                hasUnsavedChanges = false
                status = "Saved and verified \(disk.device). \(backupDescription)"
            } catch {
                self.error = "Disk save failed: \(error). \(backupDescription) Pending edits remain in memory."
                physicalDisk?.present = false
                status = "Disk save failed. Save an image or reinsert and recapture before trying another disk write."
            }
            busy = false
        }
    }

    private func writePhysicalContents(_ image: Data, disk: PhysicalDisk, original: Data, backup: URL?) async throws {
        try await Task.detached {
            try MediaIO.validateFloppySave(image, original: original)
            if let backup {
                try MediaIO.create(original, at: backup)
                guard try MediaIO.readImage(backup) == original else {
                    throw MediaError.message("Backup read-back failed. No disk write performed.")
                }
            }
        }.value
        guard physicalDisk?.present == true, physicalDisk?.token == disk.token else {
            throw MediaError.message("Floppy removed or snapshot replaced. No disk write performed.")
        }
        try await disk.access.save(token: disk.token, image: image)
    }

    func writeInsertedFloppy(device: String, backup: URL?, stillPresent: @escaping @MainActor () -> Bool,
                             completion: @escaping @MainActor () -> Void) {
        guard canWriteToFloppy, let imageData = volume?.sectorData else {
            error = "Only clean 1.44 MB HFS images without sector tags can be written to a USB floppy."
            completion()
            return
        }
        busy = true
        status = backup == nil ? "Writing \(device) without a backup..." : "Reading and backing up \(device)..."
        Task {
            var backupVerified = false
            do {
                let access = try physicalAccessFactory()
                guard stillPresent() else { throw MediaError.message("Floppy was removed or replaced. No write performed.") }
                if let backup {
                    let snapshot = try await access.capture(device: device)
                    guard stillPresent() else { throw MediaError.message("Floppy was removed or replaced. No write performed.") }
                    try await Task.detached {
                        try MediaIO.validateFloppySave(imageData, original: snapshot.image)
                        try MediaIO.create(snapshot.image, at: backup)
                        guard try MediaIO.readImage(backup) == snapshot.image else {
                            throw MediaError.message("Backup read-back failed. No write performed.")
                        }
                    }.value
                    backupVerified = true
                    guard stillPresent() else { throw MediaError.message("Floppy was removed or replaced. No write performed.") }
                    status = "Writing and verifying \(device)..."
                    try await access.save(token: snapshot.token, image: imageData)
                } else {
                    status = "Writing and verifying \(device) without a backup..."
                    try await access.writeWithoutBackup(device: device, image: imageData)
                }
                status = "Wrote and verified \(device). " + (backup.map { "Original backup: \($0.path)" } ?? "No backup was created.")
            } catch {
                let backupStatus = backup.map {
                    backupVerified ? "Verified backup: \($0.path)." : "Backup not verified; check \($0.path)."
                } ?? "No backup was created."
                self.error = "Floppy write failed: \(error). \(backupStatus) The source image remains unchanged."
                status = "Write failed. The floppy may be partially written; inspect it before trying again."
            }
            busy = false
            completion()
        }
    }

    func renameItem(_ id: UInt32) {
        guard canEditFolders, let item = volume?.entries.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = "Rename \(item.name)"
        alert.informativeText = "Names must fit \(volume?.fileSystem == .mfs && !item.isDirectory ? 63 : 31) Mac Roman bytes. The change stays in memory until saved."
        let field = NSTextField(string: item.name)
        field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        changeItem(id, name: field.stringValue)
    }

    func renameVolume(_ name: String) {
        guard canEditFolders, let volume, name != volume.volumeName else { return }
        busy = true
        Task {
            do {
                let result = try await Task.detached {
                    let image = try volume.renamingVolume(name)
                    let copy = try HFSVolume(data: image)
                    return (image, copy, ImageIconCatalog(volume: copy))
                }.value
                if result.0 != imageData {
                    self.volume = result.1
                    imageData = result.0
                    hasUnsavedChanges = true
                    loadIcons(result.2)
                    status = "Disk renamed in memory. Use Save or Save As to keep the change."
                }
            } catch { self.error = String(describing: error) }
            busy = false
        }
    }

    func rebuildFinderDesktop() {
        guard canInsertFiles, let volume else { return }
        busy = true
        status = "Rebuilding Finder desktop in memory..."
        Task {
            do {
                let result = try await Task.detached {
                    let image = try volume.rebuildingFinderDesktop()
                    let copy = try HFSVolume(data: image)
                    return (image, copy, ImageIconCatalog(volume: copy))
                }.value
                if result.0 != imageData {
                    self.volume = result.1
                    imageData = result.0
                    hasUnsavedChanges = true
                    loadIcons(result.2)
                    status = "Finder desktop rebuilt in memory. Use Save or Save As to keep the changes."
                } else {
                    status = "Finder desktop is already up to date."
                }
            } catch {
                self.error = String(describing: error)
                status = "Finder desktop rebuild failed. Pending image contents remain unchanged."
            }
            busy = false
        }
    }

    func chooseMoveDestination(_ id: UInt32) {
        guard canEditFolders, let volume else { return }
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
        guard canCreateFolders, (movingItem == nil || canEditFolders), let volume else { return }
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
                        candidate.isDirectory && !volume.entries.contains(where: { $0.id == candidate.id })
                    }) else { throw MediaError.message("New folder missing after creation.") }
                    let image: Data
                    if let movingItem {
                        image = try folderVolume.changingItem(id: movingItem, parentID: folder.id)
                    } else { image = folderImage }
                    let synchronized = try HFSVolume(data: image).synchronizingFinderDesktop(after: volume)
                    let copy = try HFSVolume(data: synchronized)
                    return (image: synchronized, volume: copy, catalog: ImageIconCatalog(volume: copy), folderID: folder.id)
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
                    let staged = try volume.changingItem(id: id, name: name, parentID: parentID)
                    let image = try HFSVolume(data: staged).synchronizingFinderDesktop(after: volume)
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
        guard canEditFolders, let volume, !ids.isEmpty else { return }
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
                    guard image != nil else { throw MediaError.message("No items were moved.") }
                    let synchronized = try current.synchronizingFinderDesktop(after: volume)
                    let copy = try HFSVolume(data: synchronized)
                    return (synchronized, copy, ImageIconCatalog(volume: copy))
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
        if volume == nil {
            guard canDeleteSelection, let desktop = lisaDesktopVolume else { return }
            let ids = selectedReadOnlyIDs.sorted(by: >)
            let items = desktop.entries.filter { selectedReadOnlyIDs.contains($0.id) }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = items.count == 1 ? "Delete \(items[0].name)?" : "Delete \(items.count) selected documents?"
            alert.informativeText = "This deletes the selected Office documents and their backing files. Changes remain in memory until saved. Keep a backup of the original image."
            alert.addButton(withTitle: "Delete")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            deleteLisaDocuments(ids)
            return
        }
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

    func deleteLisaDocuments(_ ids: [Int]) {
        guard canDeleteSelection, let image = imageData, !ids.isEmpty,
              Set(ids) == selectedReadOnlyIDs else { return }
        busy = true
        Task {
            do {
                let result = try await Task.detached {
                    var staged = image
                    for id in ids.sorted(by: >) {
                        staged = try LisaVolume.deletingDesktopDocument(in: staged, entryID: id)
                    }
                    let volume = try LisaVolume(data: staged)
                    guard let desktop = try LisaDesktopVolume(volume: volume) else {
                        throw LisaError.invalid("missing Office Desktop after deletion")
                    }
                    return (staged, volume, desktop)
                }.value
                applyLisaImage(result.0, volume: result.1, desktop: result.2)
                status = "Deleted \(ids.count) Office documents in memory. Use Save or Save As to keep the change."
            } catch { self.error = String(describing: error) }
            busy = false
        }
    }

    func applyLisaImage(_ image: Data, volume: LisaVolume, desktop: LisaDesktopVolume) {
        imageData = image
        readOnlyVolume = volume
        lisaDesktopVolume = desktop
        selectedReadOnlyIDs = []
        documentID = UUID()
        hasUnsavedChanges = true
    }

    func applyPascalImage(_ image: Data, volume: PascalVolume) {
        imageData = image
        readOnlyVolume = volume
        selectedReadOnlyIDs = []
        documentID = UUID()
        hasUnsavedChanges = true
    }

    func deleteItems(_ ids: [UInt32]) {
        guard canInsertFiles, let volume, !ids.isEmpty else { return }
        busy = true
        Task {
            do {
                let result = try await Task.detached {
                    let staged = try volume.deletingItems(ids: ids)
                    let image = try HFSVolume(data: staged).synchronizingFinderDesktop(after: volume)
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

    func receiveImageOpenDrop(_ providers: [NSItemProvider], openImageWindow: @escaping (URL) -> Void) -> Bool {
        guard !busy, volume == nil, !providers.isEmpty else { return false }
        guard providers.allSatisfy({
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                && !$0.hasItemConformingToTypeIdentifier(ImageDragPayload.type)
        }) else {
            error = "Drop local files, folders, or disk images."
            return false
        }
        error = nil
        busy = true
        Task {
            do {
                var urls: [URL] = []
                for provider in providers {
                    let data = try await dropData(provider, type: UTType.fileURL.identifier)
                    guard let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else {
                        throw MediaError.message("Drop must contain local file URLs.")
                    }
                    urls.append(url)
                }
                var images: [URL] = []
                var items: [URL] = []
                for url in urls {
                    if ["img", "image", "dsk", "dc42", "dmg"].contains(url.pathExtension.lowercased()),
                       !(try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory ?? false) {
                        images.append(url)
                    } else {
                        items.append(url)
                    }
                }
                busy = false
                for url in images { openImageWindow(url) }
                if !items.isEmpty { createBlankImage(importing: items) }
            } catch {
                busy = false
                self.error = String(describing: error)
            }
        }
        return true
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
        if let readOnlyVolume = displayedReadOnlyVolume {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = readOnlyVolume.name
            panel.message = "Choose a NEW folder for raw file bytes. Filesystem-specific metadata is not exported."
            guard panel.runModal() == .OK, let url = panel.url else { return }
            busy = true
            Task {
                do {
                    try await Task.detached { try ReadOnlyExport.export(readOnlyVolume, to: url) }.value
                    status = "Exported raw file bytes to \(url.path)"
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } catch { self.error = String(describing: error) }
                busy = false
            }

            return
        }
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

    func exportSelectedReadOnlyFiles() {
        guard let readOnlyVolume = displayedReadOnlyVolume, canExportReadOnlySelection else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(readOnlyVolume.name) Selection"
        panel.message = "Choose a NEW folder for the selected items and their contents."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let ids = selectedReadOnlyIDs
        busy = true
        Task {
            do {
                try await Task.detached { try ReadOnlyExport.exportItems(readOnlyVolume, ids: ids, to: url) }.value
                status = "Exported selected items to \(url.path)"
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch { self.error = String(describing: error) }
            busy = false
        }
    }

    func replaceFork(_ fork: HFSFork) {
        guard canReplaceFork, let volume, let selection else { return }
        let input = NSOpenPanel()
        input.message = volume.fileSystem == .mfs
            ? "Choose a replacement fork. Changes remain in memory until saved."
            : "Choose a replacement with EXACTLY the existing fork's byte length."
        guard input.runModal() == .OK, let replacement = input.url else { return }
        busy = true
        Task {
            do {
                let result = try await Task.detached {
                    let bytes = try MediaIO.readFile(replacement)
                    let staged = try volume.replacingFork(id: selection, fork: fork, with: bytes)
                    let image = fork == .resource
                        ? try HFSVolume(data: staged).synchronizingFinderDesktop(after: volume) : staged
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
final class ApplicationDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    private var models: [ObjectIdentifier: WeakModel] = [:]
    private var pendingURLs: [URL] = []
    private var openImageWindow: ((ImageWindowRequest) -> Void)?
    private var monitor: FloppyMonitor?
    private var driveMonitor: FloppyDriveMonitor?
    @Published private(set) var floppyDriveCount = 0
    private var pendingDevices: [String] = []
    @Published private(set) var requestedDevices: Set<String> = []
    private var deviceGenerations: [String: UUID] = [:]
    private var preparingFloppyWrite = false
    @Published var physicalAccessEnabled = false
    private let deviceService = SMAppService.daemon(plistName: DeviceService.plist)

    static func shouldRegisterPhysicalService(_ status: SMAppService.Status) -> Bool {
        status == .notRegistered || status == .notFound
    }

    func enablePhysicalAccess() {
        do {
            if Self.shouldRegisterPhysicalService(deviceService.status) { try deviceService.register() }
            if deviceService.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            } else if deviceService.status != .enabled {
                throw MediaError.message("The physical helper is not enabled. Check Login Items & Extensions in System Settings and verify the installed app contains its signed helper.")
            }
            try startPhysicalDetection()
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not enable USB floppy access"
            alert.informativeText = String(describing: error)
            alert.runModal()
        }
    }

    func disablePhysicalAccess() {
        guard !models.values.compactMap(\.value).contains(where: \.busy) else {
            showBusyAlert()
            return
        }
        Task {
            do {
                try await deviceService.unregister()
                monitor?.stop()
                monitor = nil
                driveMonitor?.stop()
                driveMonitor = nil
                floppyDriveCount = 0
                pendingDevices.removeAll()
                requestedDevices.removeAll()
                deviceGenerations.removeAll()
                physicalAccessEnabled = false
                for model in models.values.compactMap(\.value) {
                    if let device = model.physicalDisk?.device { model.physicalDiskRemoved(device) }
                }
            } catch {
                let alert = NSAlert()
                alert.messageText = "Could not disable USB floppy access"
                alert.informativeText = String(describing: error)
                alert.runModal()
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        do { try startPhysicalDetection() }
        catch {
            let alert = NSAlert()
            alert.messageText = "USB floppy detection failed"
            alert.informativeText = String(describing: error)
            alert.runModal()
        }
    }

    private func startPhysicalDetection() throws {
        guard deviceService.status == .enabled else {
            monitor?.stop()
            monitor = nil
            driveMonitor?.stop()
            driveMonitor = nil
            floppyDriveCount = 0
            for device in requestedDevices {
                for model in models.values.compactMap(\.value) { model.physicalDiskRemoved(device) }
            }
            pendingDevices.removeAll()
            requestedDevices.removeAll()
            deviceGenerations.removeAll()
            physicalAccessEnabled = false
            return
        }
        physicalAccessEnabled = true
        if driveMonitor == nil {
            let driveMonitor = FloppyDriveMonitor(changed: { [weak self] count in
                self?.updateFloppyDriveCount(count)
            }, failed: { [weak self] message in
                self?.driveMonitor = nil
                let alert = NSAlert()
                alert.messageText = "USB floppy drive detection failed"
                alert.informativeText = message
                alert.runModal()
            })
            try driveMonitor.start()
            self.driveMonitor = driveMonitor
        }
        guard monitor == nil else { return }
        let monitor = FloppyMonitor(inserted: { [weak self] device in
            self?.physicalDiskInserted(device)
        }, removed: { [weak self] device in
            self?.physicalDiskRemoved(device)
        })
        try monitor.start()
        self.monitor = monitor
    }

    func updateFloppyDriveCount(_ count: Int) {
        guard floppyDriveCount != count else { return }
        floppyDriveCount = count
    }

    func physicalDiskInserted(_ device: String) {
        guard requestedDevices.insert(device).inserted else { return }
        deviceGenerations[device] = UUID()
        guard !preparingFloppyWrite else { return }
        pendingDevices.append(device)
        flushOpenRequests()
    }

    func physicalDiskRemoved(_ device: String) {
        requestedDevices.remove(device)
        deviceGenerations.removeValue(forKey: device)
        pendingDevices.removeAll { $0 == device }
        for model in models.values.compactMap(\.value) { model.physicalDiskRemoved(device) }
    }

    func beginFloppyWrite() -> Bool {
        guard physicalAccessEnabled, floppyDriveCount == 1, !preparingFloppyWrite else { return false }
        preparingFloppyWrite = true
        pendingDevices.removeAll()
        return true
    }

    func endFloppyWrite() { preparingFloppyWrite = false }

    func floppyWriteGeneration(_ device: String) -> UUID? { deviceGenerations[device] }

    func isFloppyWriteTarget(_ device: String, generation: UUID) -> Bool {
        physicalAccessEnabled && floppyDriveCount == 1 && preparingFloppyWrite && deviceGenerations[device] == generation
            && requestedDevices.count == 1
    }

    func writeFocusedImageToFloppy(_ source: Model) {
        guard source.canWriteToFloppy else {
            source.error = "Only clean 1.44 MB HFS images without sector tags can be written to a USB floppy."
            return
        }
        guard !models.values.compactMap(\.value).contains(where: \.busy) else {
            source.error = "Wait for disk operations in other windows to finish."
            return
        }
        guard beginFloppyWrite() else {
            source.error = "Enable USB floppy access and connect exactly one USB floppy drive before starting."
            return
        }
        source.busy = true
        var started = false
        defer { if !started { source.busy = false } }
        func cancel() { endFloppyWrite() }
        while !requestedDevices.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Eject the current floppy"
            alert.informativeText = "Eject and remove the floppy from the USB drive, including any floppy open in another MacFloppy window. Unsaved contents in those windows remain in memory. Click Continue only after removal."
            alert.addButton(withTitle: "Continue")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() != .alertFirstButtonReturn { cancel(); return }
        }
        while requestedDevices.count != 1 {
            let alert = NSAlert()
            alert.messageText = "Insert the destination floppy"
            alert.informativeText = "Insert a 1.44 MB USB floppy into the drive. If macOS offers Initialize, Eject or Ignore, choose Ignore. If mounted, eject it and insert an unmounted disk. Click Continue after insertion."
            alert.addButton(withTitle: "Continue")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() != .alertFirstButtonReturn { cancel(); return }
        }
        guard let device = requestedDevices.first, let generation = floppyWriteGeneration(device) else { cancel(); return }
        do {
            try MediaIO.checkFloppyWriteTarget(device)
        } catch {
            cancel()
            source.error = "Cannot use \(device) as the destination: \(error). Eject any mounted volume and reinsert an unmounted floppy. No write was performed."
            return
        }
        guard isFloppyWriteTarget(device, generation: generation) else {
            cancel()
            source.error = "The destination floppy changed. Start again; no write was performed."
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Erase \(device) and write \(source.volume?.volumeName ?? "this image")?"
        alert.informativeText = "All contents of this floppy will be replaced. Choose a backup or explicitly skip it. The disk must remain unmounted; do not remove or swap it during the operation."
        alert.addButton(withTitle: "Choose Backup and Write")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Skip Backup...")
        let response = alert.runModal()
        let backup: URL?
        if response == .alertThirdButtonReturn {
            let warning = NSAlert()
            warning.alertStyle = .warning
            warning.messageText = "Erase without reading or backing up?"
            warning.informativeText = "The original contents will not be read, compared, or recoverable. A swapped disk or unexpected contents may not be detected. A failure may leave the floppy partially written. The completed write will be read back."
            warning.addButton(withTitle: "Cancel")
            warning.addButton(withTitle: "Erase Without Backup")
            guard warning.runModal() == .alertSecondButtonReturn else { cancel(); return }
            backup = nil
        } else {
            guard let choice = PhysicalWriteBackup.choose(response: response, filename: "Floppy-before-write.img") else { cancel(); return }
            backup = choice.url
        }
        guard isFloppyWriteTarget(device, generation: generation) else {
            cancel()
            source.error = "The destination floppy changed. Start again; no write was performed."
            return
        }
        source.busy = false
        started = true
        source.writeInsertedFloppy(device: device, backup: backup, stillPresent: { [weak self] in
            self?.isFloppyWriteTarget(device, generation: generation) == true
        }, completion: { [weak self] in self?.endFloppyWrite() })
    }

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
        let devices = pendingDevices
        pendingDevices.removeAll()
        for device in devices { openImageWindow(ImageWindowRequest(device: device)) }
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
    let physicalDevice: String?

    init(url: URL) {
        id = UUID()
        self.url = url
        physicalDevice = nil
    }

    init(device: String) {
        id = UUID()
        url = URL(fileURLWithPath: device)
        physicalDevice = device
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
        Window("MacFloppy Help", id: "help") {
            MacFloppyHelp()
        }
    }
}

private struct MacFloppyHelp: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("MacFloppy Help").font(.largeTitle)
                section("Images", """
                    Open a raw HFS or MFS image or an uncompressed Disk Copy 4.2 image. \
                    Use New blank image to create nonbootable HFS, MFS or Lisa OS 2.0/3.1 400K images. \
                    HFS/MFS images accept dropped files and folders; Lisa images accept MacFloppy Lisa document packages. \
                    Dropped image files open in separate windows.

                    Add, drag, copy, paste, rename, move or delete items where the image permits editing. \
                    Double-click the disk name to rename it. Double-click an item name, or click and \
                    pause without moving the pointer, to edit it in the list. Return applies the name; \
                    Escape cancels. \
                    Rebuild Desktop (Experimental) creates or updates supported Finder associations. Content edits \
                    synchronize an existing desktop; unsupported metadata or insufficient space can \
                    prevent the edit. Compressed Finder bundles cannot currently be rebuilt; use a \
                    classic Mac Finder for those disks. Use Save As and test the result in your intended classic Mac. \
                    Save replaces the opened image after confirmation; Save As creates a new image. \
                    Damaged recovery images and tagged Macintosh Disk Copy images are read-only.

                    Pascal filesystem images, tagged Lisa OS 1 Twiggy images, and tagged 400K \
                    Lisa OS 2 and 3 Disk Copy images can be browsed and exported. Pascal supports \
                    flat-file copy, paste, drag and drop; folders, resource forks and filenames over \
                    15 MacRoman bytes are rejected. Tagged Pascal images remain read-only. On supported \
                    Lisa OS 2 and 3 Desktop images, document and stationery copy, paste, drag-copy and \
                    deletion are supported. Drag a document to Finder to choose a raw file or \
                    a restorable MacFloppy package; drop or paste the package onto a supported \
                    Lisa OS 2 or 3 Desktop to restore it. Copying between OS versions is unsupported. \
                    Use Save As, keep the original and verify \
                    the result in Lisa OS. \
                    File > Create deserialized copy clears recognized Lisa OS 2/3 tool serialization fields in a new image; \
                    the opened image is unchanged and unrecognized layouts are refused. \
                    MacFloppy > Check for Updates compares the installed version with the latest stable GitHub release \
                    and can open its release page. \
                    Export files creates a new folder containing \
                    raw file bytes. Filesystem-specific metadata and text formatting are not converted. Select files or folders \
                    and choose Export selected, or drag them to Finder. Command-click selects multiple \
                    items. Other read-only formats cannot be copied directly into another \
                    MacFloppy image. Bootable-disk creation is not supported.
                    """)
                section("USB floppy setup", """
                    Install the signed, notarized app in Applications. Enable USB floppy access in \
                    MacFloppy and approve the helper in System Settings > General > Login Items & Extensions.

                    On the tested Mac, physical access also requires adding MacFloppy to System Settings > \
                    Privacy & Security > Full Disk Access and restarting the app. This is a broad permission; \
                    ordinary image editing does not require it.

                    Standard USB drives support 1.44 MB MFM disks, not Macintosh 400K/800K GCR disks. \
                    If macOS offers Initialize, Eject or Ignore, choose Ignore to avoid erasing the disk.
                    """)
                section("Reading and writing floppies", """
                    Inserting a supported floppy opens a snapshot in a new window. Save writes its edits \
                    back to the disk; Save As creates an image without writing the disk.

                    Write to floppy writes the current window's clean 1.44 MB HFS image to a destination \
                    floppy. Connect one recognized USB floppy drive; it may be empty. Follow the prompts \
                    to remove any current disk, insert the destination, confirm the device and choose a backup.

                    Writing erases the entire destination. A backup is recommended. If you explicitly skip \
                    the backup, the original contents are not read or compared before writing and cannot \
                    be recovered; a swapped disk or unexpected contents may not be detected. Both options \
                    read back the completed write. A timeout or connection failure can leave the outcome \
                    unknown: keep any backup and check the disk before retrying.
                    """)
                section("Troubleshooting", """
                    Write protected: remove the floppy and close its write-protect hole with the sliding tab. \
                    Do not cover the separate high-density hole. Reinsert the disk and retry.

                    Operation not permitted: check helper approval and Full Disk Access. \
                    A mounted disk must be unmounted before physical access.

                    After updating the app, disable USB access before replacement and enable it afterward. \
                    If a helper connection error persists, restart the Mac. Use disposable media when \
                    testing physical writes.
                    """)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
        .frame(minWidth: 520, idealWidth: 650, minHeight: 420, idealHeight: 650)
    }

    private func section(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Text(text)
        }
    }
}

private struct ImageWindow: View {
    @StateObject private var model = Model()
    @ObservedObject private var lisaIconCache = LisaApplicationIconCache.shared
    @State private var rootTargeted = false
    @State private var openedRequest = false
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var appDelegate: ApplicationDelegate
    let request: ImageWindowRequest?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button("New blank image...") { model.createBlankImage() }
                    Button("Open image...", action: model.openImage)
                    Button(appDelegate.physicalAccessEnabled ? "Disable USB floppy access..." : "Enable USB floppy access...") {
                        if appDelegate.physicalAccessEnabled { appDelegate.disablePhysicalAccess() }
                        else { appDelegate.enablePhysicalAccess() }
                    }
                    Button("Export files...", action: model.exportFiles).disabled(model.volume == nil && model.readOnlyVolume == nil)
                    if model.readOnlyVolume != nil {
                        Button("Export selected...", action: model.exportSelectedReadOnlyFiles)
                            .disabled(!model.canExportReadOnlySelection)
                    }
                    Button("Add files or folders...", action: model.chooseFilesToInsert).disabled(!model.canInsertFiles)
                    if model.busy { ProgressView().controlSize(.small) }
                    Spacer()
                    Text(model.hasUnsavedChanges ? "UNSAVED CHANGES" : "NO PENDING CHANGES").font(.caption).foregroundStyle(.secondary)
                }
                ScrollView(.horizontal) {
                  HStack {
                    Button("Save") { model.saveImage() }.disabled(!model.canSave)
                    Button("Save As...") { model.saveImage(asCopy: true) }
                        .disabled(!model.canSaveAs)
                    Button("Write to floppy...") { appDelegate.writeFocusedImageToFloppy(model) }
                        .disabled(!model.canWriteToFloppy || !appDelegate.physicalAccessEnabled || appDelegate.floppyDriveCount == 0)
                    Button("New folder...") { model.createFolder() }.disabled(!model.canCreateFolders)
                    Button("Rebuild Desktop (Experimental)") { model.rebuildFinderDesktop() }.disabled(!model.canInsertFiles)
                    Button("Copy") { model.copySelection() }
                        .disabled(model.selectedIDs.isEmpty && !model.canDeleteSelection)
                    Button("Paste") { model.pasteItems() }.disabled(!model.canInsertFiles && !model.canEditLisaDesktop)
                    if let id = model.selection, id != 2, model.selectedIDs.count == 1 {
                        Button("Rename...") { model.renameItem(id) }.disabled(!model.canEditFolders)
                        Button("Move to folder...") { model.chooseMoveDestination(id) }.disabled(!model.canEditFolders)
                    }
                    if !model.selectedIDs.isEmpty || !model.selectedReadOnlyIDs.isEmpty {
                        Button("Delete...") { model.deleteSelection() }.disabled(!model.canDeleteSelection)
                    }
                  }
                }
                .scrollIndicators(.hidden)
                if let disk = model.displayedReadOnlyVolume {
                    Text(disk.name).font(.title2)
                    Text("\(disk.formatDescription) — \(model.lisaEditingStatusDescription)")
                        .font(.caption).foregroundStyle(.secondary)
                    if model.lisaDesktopVolume != nil {
                        Picker("View", selection: $model.showsLisaDesktop) {
                            Text("Desktop").tag(true)
                            Text("Raw files").tag(false)
                        }
                        .pickerStyle(.segmented)
                        .fixedSize()
                        .disabled(model.busy)
                    }
                    ReadOnlyOutline(model: model, volume: disk)
                } else if let volume = model.volume {
                    EditableVolumeName(model: model, name: volume.volumeName)
                    Text("\(volume.totalAllocationBlocks) allocation blocks; \(volume.freeAllocationBlocks) free.")
                        .font(.caption).foregroundStyle(.secondary)
                    ImageOutline(model: model, volume: volume)
                } else if let inspection = model.unrecognizedImage {
                    ContentUnavailableView(
                        inspection.hasData ? "Disk contains data" : "Blank sector data",
                        systemImage: "externaldrive",
                        description: Text("No supported filesystem was recognized; there are no files to display.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView {
                        VStack(spacing: 12) {
                            FloppyDiskIcon()
                                .stroke(style: StrokeStyle(lineWidth: 2.5, lineJoin: .round))
                                .frame(width: 48, height: 48)
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                            Text("Open, edit and create new\nClassic Mac floppy images")
                                .multilineTextAlignment(.center)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Text(model.status).font(.callout).textSelection(.enabled)
                if model.volume != nil {
                    Text("Supported image files use a thumbnail of their data fork; other files use original classic icons when available. Previews do not modify either fork or assign Finder custom icons. Type and creator are original four-character codes.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(20)
            .contentShape(Rectangle())
            .background(rootTargeted && !model.busy && model.readOnlyVolume == nil && (model.volume == nil || model.canInsertFiles)
                        ? Color.accentColor.opacity(0.08) : Color.clear)
            .onDrop(of: [ImageDragPayload.type, UTType.fileURL.identifier], isTargeted: $rootTargeted) { providers in
                if model.readOnlyVolume != nil { return false }
                if model.volume == nil {
                    return model.receiveImageOpenDrop(providers) { url in
                        openWindow(id: "image", value: ImageWindowRequest(url: url))
                    }
                }
                return model.receiveDrop(providers, into: 2)
            }
            .frame(minWidth: 1040, maxWidth: .infinity, minHeight: 540, maxHeight: .infinity, alignment: .topLeading)
            .disabled(model.busy)
            .background(WindowLifecycle(model: model, appDelegate: appDelegate))
            .focusedSceneObject(model)
            .onAppear {
                do {
                    try lisaIconCache.refreshCount()
                } catch {
                    model.error = "Could not read the Lisa application icon cache: \(error)"
                }
                appDelegate.installOpenHandler { request in openWindow(id: "image", value: request) }
                if !openedRequest, let request {
                    openedRequest = true
                    if let device = request.physicalDevice { model.openPhysicalDisk(device) }
                    else { model.openImage(at: request.url) }
                }
            }
            .navigationTitle(model.source?.lastPathComponent ?? "MacFloppy")
            .alert("MacFloppy", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
                Button("OK") { model.error = nil }
            } message: { Text(model.error ?? "") }
    }
}

private struct EditableVolumeName: View {
    @ObservedObject var model: Model
    let name: String
    @State private var editing = false
    @State private var value = ""
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if editing {
                TextField("Disk name", text: $value)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .onSubmit { finish() }
                    .onExitCommand { editing = false }
                    .onChange(of: focused) { _, isFocused in
                        if !isFocused && editing { finish() }
                    }
            } else {
                Text(name)
                    .onTapGesture(count: 2) {
                        guard model.canEditFolders else { return }
                        value = name
                        editing = true
                        focused = true
                    }
                    .help(model.canEditFolders ? "Double-click to rename the disk" : "Disk editing is unavailable")
            }
        }
        .font(.title2)
    }

    private func finish() {
        editing = false
        model.renameVolume(value)
    }
}

private struct FloppyDiskIcon: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 0.08, y: 0.04))
        path.addLine(to: CGPoint(x: 0.78, y: 0.04))
        path.addLine(to: CGPoint(x: 0.96, y: 0.22))
        path.addLine(to: CGPoint(x: 0.96, y: 0.96))
        path.addLine(to: CGPoint(x: 0.04, y: 0.96))
        path.addLine(to: CGPoint(x: 0.04, y: 0.08))
        path.closeSubpath()
        path.addRect(CGRect(x: 0.24, y: 0.04, width: 0.46, height: 0.32))
        path.addRect(CGRect(x: 0.52, y: 0.10, width: 0.10, height: 0.20))
        path.addRoundedRect(in: CGRect(x: 0.20, y: 0.52, width: 0.60, height: 0.44),
                            cornerSize: CGSize(width: 0.04, height: 0.04))
        return path.applying(CGAffineTransform(a: rect.width, b: 0, c: 0, d: rect.height,
                                              tx: rect.minX, ty: rect.minY))
    }
}

private struct ImageCommands: Commands {
    @FocusedObject private var model: Model?
    @ObservedObject private var lisaIconCache = LisaApplicationIconCache.shared
    @Environment(\.openWindow) private var openWindow
    @State private var isCheckingForUpdates = false

    private func checkForUpdates() {
        guard !isCheckingForUpdates else { return }
        isCheckingForUpdates = true
        Task {
            defer { isCheckingForUpdates = false }
            do {
                guard let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else {
                    throw GitHubUpdateCheckError.currentVersionUnavailable
                }
                let result = try await GitHubUpdateChecker.check(currentVersion: currentVersion)
                if result.isUpdateAvailable {
                    let alert = NSAlert()
                    alert.alertStyle = .informational
                    alert.messageText = "Update Available"
                    alert.informativeText = "MacFloppy \(result.latestVersion) is available. You are using version \(result.currentVersion)."
                    alert.addButton(withTitle: "Open Release")
                    alert.addButton(withTitle: "Later")
                    if alert.runModal() == .alertFirstButtonReturn,
                       !NSWorkspace.shared.open(result.releaseURL) {
                        showUpdateError(
                            title: "Could Not Open Release Page",
                            message: "MacFloppy could not open \(result.releaseURL.absoluteString)."
                        )
                    }
                } else {
                    let alert = NSAlert()
                    alert.alertStyle = .informational
                    alert.messageText = "You're Up to Date"
                    alert.informativeText = "MacFloppy \(result.currentVersion) is the latest available release."
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                }
            } catch {
                showUpdateError(title: "Could Not Check for Updates", message: error.localizedDescription)
            }
        }
    }

    private func showUpdateError(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    var body: some Commands {
            CommandGroup(replacing: .newItem) {
                Button("New...") { openWindow(id: "image") }.keyboardShortcut("n")
                Button("New blank image...") { model?.createBlankImage() }
                    .disabled(model == nil || model?.busy == true)
                Button("Open image...") { model?.openImage() }.keyboardShortcut("o")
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
                    .disabled(model?.canSaveAs != true)
                Button("Create deserialized copy...") { model?.createLisaDeserializedCopy() }
                    .disabled(model?.canCreateLisaDeserializedCopy != true)
                Button("Clear icon cache") {
                    do {
                        try lisaIconCache.clear()
                    } catch {
                        model?.error = "Could not clear the Lisa application icon cache: \(error)"
                    }
                }
                .disabled(model == nil || model?.busy == true || lisaIconCache.cachedIconCount == 0)
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates...") { checkForUpdates() }
                    .disabled(isCheckingForUpdates)
            }
            CommandGroup(after: .pasteboard) {
                Button("Delete...") { model?.deleteSelection() }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(model?.canDeleteSelection != true)
            }
            CommandGroup(replacing: .help) {
                Button("MacFloppy Help") { openWindow(id: "help") }
            }
    }
}

