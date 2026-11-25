import SwiftUI
import AppKit
import HFSCore
import FloppyIO

@MainActor
final class Model: ObservableObject {
    @Published var volume: HFSVolume?
    @Published var source: URL?
    @Published var selection: UInt32?
    @Published var busy = false
    @Published var error: String?
    @Published var status = "Open a raw or Disk Copy 4.2 classic-HFS image to inspect or export it."
    @Published var mountedImage: MountedImage?
    @Published var icons: [UInt32: NSImage] = [:]
    @Published var iconDiagnostics: [UInt32: String] = [:]
    private let imageMounter = ImageMounter()

    var canInsertFiles: Bool {
        !busy && mountedImage == nil && volume?.cleanlyUnmounted == true && volume?.supportsForkReplacement == true
    }

    var insertionDirectory: HFSEntry? {
        guard let volume else { return nil }
        let selected = volume.entries.first { $0.id == selection }
        let id = selected.map { $0.isDirectory ? $0.id : $0.parentID } ?? 2
        return volume.entries.first { $0.id == id && $0.isDirectory }
    }

    private func loadIcons(_ catalog: ClassicIconCatalog) {
        icons = [:]
        iconDiagnostics = catalog.diagnostics
        for (id, data) in catalog.icons {
            if let image = NSImage(data: data), image.isValid {
                icons[id] = image
            } else {
                iconDiagnostics[id] = "macOS could not decode the recovered classic icon family."
            }
        }
    }

    func openImage() {
        guard mountedImage == nil else {
            error = "Eject the mounted image before opening another image."
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose a raw or Disk Copy 4.2 HFS image (.img, .image, etc.). Physical disks are captured using the bundled CLI."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true
        Task {
            do {
                let result = try await Task.detached {
                    let volume = try HFSVolume(data: MediaIO.readImage(url))
                    return (volume: volume, catalog: ClassicIconCatalog(volume: volume))
                }.value
                volume = result.volume
                source = url
                selection = nil
                loadIcons(result.catalog)
                status = result.volume.cleanlyUnmounted ? "Opened read-only (\(result.volume.imageFormat.rawValue)): \(url.lastPathComponent)"
                    : "Warning: not cleanly unmounted. Recovery reads only; writes are refused."
                if !result.volume.supportsForkReplacement {
                    status += " Sector tags present; image edits are disabled to preserve tag metadata."
                }
                status += " \(icons.count) original icon previews."
                if !iconDiagnostics.isEmpty {
                    status += " \(iconDiagnostics.count) icon warnings; select a file for details."
                }
            } catch { self.error = String(describing: error) }
            busy = false
        }
    }

    func chooseFilesToInsert() {
        guard canInsertFiles else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.treatsFilePackagesAsDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = "Choose regular files to add to \(insertionDirectory?.name ?? "the selected folder") in a NEW HFS image."
        guard panel.runModal() == .OK else { return }
        insertFiles(panel.urls)
    }

    @discardableResult
    func insertFiles(_ urls: [URL]) -> Bool {
        guard canInsertFiles, let volume, let directory = insertionDirectory, !urls.isEmpty else { return false }
        guard urls.allSatisfy(\.isFileURL) else {
            error = "Only local regular files can be imported."
            return false
        }
        let output = NSSavePanel()
        output.nameFieldStringValue = volume.imageFormat == .diskCopy42 ? "Modified.image" : "Modified.img"
        output.message = "Save a NEW image with files added to \(directory.name). Existing outputs and the original are never overwritten."
        guard output.runModal() == .OK, let destination = output.url else { return false }
        busy = true
        status = "Importing both forks and Finder metadata, rebuilding HFS trees, and verifying a new image..."
        Task {
            do {
                let result = try await Task.detached {
                    let copy = try HFSImport.addFiles(urls, to: volume, directoryID: directory.id, savingTo: destination)
                    return (volume: copy, catalog: ClassicIconCatalog(volume: copy))
                }.value
                self.volume = result.volume
                source = destination
                selection = directory.id
                loadIcons(result.catalog)
                status = "Added \(urls.count) files to \(directory.name). Opened \(destination.lastPathComponent); original unchanged."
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

    func mountImage() {
        guard let volume, mountedImage == nil else { return }
        busy = true
        status = "Mounting a private image copy read-only and verifying data/resource forks and FinderInfo..."
        let imageMounter = imageMounter
        Task {
            do {
                let mounted = try await Task.detached { try imageMounter.mount(volume) }.value
                mountedImage = mounted
                status = "Mounted a read-only HFS+ copy at \(mounted.mountPoint.path). Both forks verified; original FinderInfo archived and checked. Native scroll positions, legacy icon IDs and original-volume folder IDs may reset. Original HFS image unchanged."
                if !NSWorkspace.shared.open(mounted.contentsURL) {
                    error = "The image is mounted, but Finder could not open it. Use Show mounted disk."
                }
            } catch { self.error = String(describing: error); status = "Mount failed. See the error for activation or cleanup details." }
            busy = false
        }
    }

    func ejectImage() {
        guard let mountedImage else { return }
        busy = true
        status = "Ejecting image without force..."
        let imageMounter = imageMounter
        Task {
            do {
                try await Task.detached { try imageMounter.unmount(mountedImage) }.value
                self.mountedImage = nil
                status = "Image ejected and private snapshot removed. Original unchanged."
            } catch { self.error = String(describing: error); status = "Eject failed; the snapshot is retained. Close files using the disk before retrying." }
            busy = false
        }
    }

    func showMountedImage() {
        guard let mountedImage else { return }
        busy = true
        let imageMounter = imageMounter
        Task {
            do {
                let mounted = try await Task.detached {
                    if try imageMounter.isMounted(mountedImage) { return true }
                    try imageMounter.unmount(mountedImage)
                    return false
                }.value
                if mounted {
                    if !NSWorkspace.shared.open(mountedImage.contentsURL) {
                        error = "Finder could not open the mounted disk."
                    }
                } else {
                    self.mountedImage = nil
                    status = "Image was already ejected. Private snapshot cleaned up."
                }
            } catch { self.error = String(describing: error) }
            busy = false
        }
    }

    func replaceFork(_ fork: HFSFork) {
        guard let volume, let selection else { return }
        let input = NSOpenPanel()
        input.message = "Choose a replacement with EXACTLY the existing fork's byte length."
        guard input.runModal() == .OK, let replacement = input.url else { return }
        let output = NSSavePanel()
        output.nameFieldStringValue = volume.imageFormat == .diskCopy42 ? "Modified.image" : "Modified.img"
        output.message = "Save a NEW \(volume.imageFormat.rawValue) image. The original is never overwritten."
        guard output.runModal() == .OK, let destination = output.url else { return }
        busy = true
        Task {
            do {
                try await Task.detached {
                    let bytes = try MediaIO.readFile(replacement)
                    let image = try volume.replacingFork(id: selection, fork: fork, with: bytes)
                    try MediaIO.create(image, at: destination)
                }.value
                status = "Saved modified copy to \(destination.path). Original unchanged."
            } catch { self.error = String(describing: error) }
            busy = false
        }
    }
}

@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    weak var model: Model?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.busy || model.mountedImage != nil else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = model.busy ? "Wait for the current operation to finish." : "Eject the image before quitting."
        alert.informativeText = "MacFloppy keeps its private snapshot until the disk is safely ejected. No forced unmount will be attempted."
        alert.addButton(withTitle: "Keep MacFloppy open")
        alert.runModal()
        return .terminateCancel
    }
}

@main
struct MacFloppyApp: App {
    @StateObject private var model = Model()
    @NSApplicationDelegateAdaptor(ApplicationDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button("Open HFS image...", action: model.openImage).disabled(model.mountedImage != nil)
                    Button("Export files...", action: model.exportFiles).disabled(model.volume == nil)
                    Button("Add files to copy...", action: model.chooseFilesToInsert).disabled(!model.canInsertFiles)
                    if model.mountedImage == nil {
                        Button("Open read-only Finder copy", action: model.mountImage).disabled(model.volume == nil)
                    } else {
                        Button("Show mounted disk", action: model.showMountedImage)
                        Button("Eject", action: model.ejectImage)
                    }
                    if model.busy { ProgressView().controlSize(.small) }
                    Spacer()
                    Text("READ-ONLY BY DEFAULT").font(.caption).foregroundStyle(.secondary)
                }
                if let volume = model.volume {
                    Text(volume.volumeName).font(.title2)
                    Text("\(volume.totalAllocationBlocks) allocation blocks; \(volume.freeAllocationBlocks) free. IDs identify files unambiguously.")
                        .font(.caption).foregroundStyle(.secondary)
                    Table(volume.entries, selection: $model.selection) {
                        TableColumn("Name") { entry in
                            HStack {
                                if let icon = model.icons[entry.id] {
                                    Image(nsImage: icon).resizable().scaledToFit().frame(width: 24, height: 24)
                                } else {
                                    Image(systemName: entry.isDirectory ? "folder" : entry.fileTypeName == "APPL" ? "app" : "doc")
                                        .frame(width: 24, height: 24)
                                }
                                Text(entry.name)
                            }
                            .help(model.iconDiagnostics[entry.id] ?? (model.icons[entry.id] == nil
                                ? "No supported original icon association; showing a generic symbol."
                                : "Recovered from original resource forks."))
                        }
                        TableColumn("Type") { Text($0.fileTypeName) }.width(90)
                        TableColumn("Creator") { Text($0.creatorName) }.width(90)
                        TableColumn("ID") { Text(String($0.id)) }.width(65)
                        TableColumn("Parent") { Text(String($0.parentID)) }.width(65)
                        TableColumn("Data bytes") { Text(String($0.dataSize)) }.width(90)
                        TableColumn("Resource bytes") { Text(String($0.resourceSize)) }.width(110)
                    }
                    .dropDestination(for: URL.self) { urls, _ in model.insertFiles(urls) }
                    if let directory = model.insertionDirectory {
                        Text("Add or drop regular files into \(directory.name) (ID \(directory.id)). A new image is saved and opened. Eject the Finder copy first. Folders, overwrites, and unsupported names are refused; HFS dates have whole-second precision.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let entry = volume.entries.first(where: { $0.id == model.selection }) {
                        HStack {
                            if let icon = model.icons[entry.id] {
                                Image(nsImage: icon).resizable().interpolation(.none).scaledToFit()
                                    .frame(width: 64, height: 64)
                            }
                            Text(model.iconDiagnostics[entry.id] ?? (model.icons[entry.id] == nil
                                ? "No supported original icon for \(entry.name). Generic icons are used."
                                : "Original resource-fork icon for \(entry.name)."))
                                .font(.caption).textSelection(.enabled)
                        }
                    }
                    HStack {
                        Button("Replace data fork in copy...") { model.replaceFork(.data) }
                        Button("Replace resource fork in copy...") { model.replaceFork(.resource) }
                    }
                    .disabled(model.selection == nil || !volume.cleanlyUnmounted || !volume.supportsForkReplacement
                              || volume.entries.first(where: { $0.id == model.selection })?.isDirectory != false)
                } else {
                    ContentUnavailableView("Classic Macintosh floppy images", systemImage: "externaldrive",
                                           description: Text("USB floppy drives support 1.44 MB MFM media, not Mac 400K/800K GCR disks. FAT12 PC disks normally mount natively."))
                }
                Text(model.status).font(.callout).textSelection(.enabled)
                Text("Icon previews use classic BNDL/FREF mappings and custom-icon resources (16 and 32 pixels). They do not modify either fork or assign Finder custom icons. Type and creator are original four-character codes.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Finder opens Disk Contents inside a read-only HFS+ disk. Both forks stay in one file. Original FinderInfo is archived; only scroll positions, legacy icon IDs and original-volume folder IDs may reset. No FSKit extension is required. Eject before quitting. Original image unchanged; no physical writes.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(20)
            .frame(minWidth: 1040, minHeight: 540)
            .disabled(model.busy)
            .onAppear { appDelegate.model = model }
            .alert("MacFloppy", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
                Button("OK") { model.error = nil }
            } message: { Text(model.error ?? "") }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open HFS image...", action: model.openImage).keyboardShortcut("o")
                    .disabled(model.busy || model.mountedImage != nil)
            }
            CommandGroup(after: .newItem) {
                Button("Add files to image copy...", action: model.chooseFilesToInsert)
                    .disabled(!model.canInsertFiles)
                Button("Show mounted disk", action: model.showMountedImage)
                    .disabled(model.busy || model.mountedImage == nil)
                Button("Eject image", action: model.ejectImage)
                    .disabled(model.busy || model.mountedImage == nil)
            }
        }
    }
}

