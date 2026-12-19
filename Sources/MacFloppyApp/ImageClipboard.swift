import AppKit
import HFSCore
import FloppyIO

private struct ImageClipboard: Codable {
    static let type = NSPasteboard.PasteboardType("com.jameslockman.macfloppy.copy")
    let items: [HFSCopiedItem]
}

struct LisaClipboard: Codable {
    static let type = NSPasteboard.PasteboardType("com.jameslockman.macfloppy.lisa-document")
    static let maximumBytes = 2 * HFSVolume.maximumImageSize
    let version: Int
    let items: [LisaDocumentSnapshot]

    init(items: [LisaDocumentSnapshot]) {
        version = 1
        self.items = items
    }

    static func decode(_ data: Data) throws -> LisaClipboard {
        guard data.count <= maximumBytes else {
            throw MediaError.message("Copied documents exceed the supported size.")
        }
        let payload = try PropertyListDecoder().decode(LisaClipboard.self, from: data)
        guard payload.version == 1, !payload.items.isEmpty else {
            throw MediaError.message("The Lisa document package is empty or has an unsupported version.")
        }
        return payload
    }
}

extension Model {
    func copySelection(to pasteboard: NSPasteboard = .general) {
        if volume == nil {
            if let pascal = readOnlyVolume as? PascalVolume {
                guard canCopySelection else { return }
                do {
                    let items = try pascal.copiedItems(ids: selectedReadOnlyIDs.sorted())
                    let encoder = PropertyListEncoder()
                    encoder.outputFormat = .binary
                    let encoded = try encoder.encode(ImageClipboard(items: items))
                    pasteboard.clearContents()
                    guard pasteboard.setData(encoded, forType: ImageClipboard.type) else {
                        throw MediaError.message("Could not write the Pascal files to the clipboard.")
                    }
                    status = "Copied \(items.count) Pascal files. Select a destination and paste."
                } catch { self.error = String(describing: error) }
                return
            }
            guard canDeleteSelection, let data = lisaImageData else { return }
            do {
                let items = try selectedReadOnlyIDs.sorted().map {
                    try LisaVolume.snapshotDesktopDocument(in: data, entryID: $0)
                }
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                let encoded = try encoder.encode(LisaClipboard(items: items))
                pasteboard.clearContents()
                guard pasteboard.setData(encoded, forType: LisaClipboard.type) else {
                    throw MediaError.message("Could not write the Lisa documents to the clipboard.")
                }
                status = "Copied \(items.count) Office documents. Select a destination and paste."
            } catch { self.error = String(describing: error) }
            return
        }
        guard !busy, let volume, !selectedIDs.isEmpty else { return }
        do {
            let payload = ImageClipboard(items: try volume.copiedItems(ids: selectedIDs.sorted()))
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(payload)
            pasteboard.clearContents()
            guard pasteboard.setData(data, forType: ImageClipboard.type) else {
                throw MediaError.message("Could not write the copied items to the clipboard.")
            }
            status = "Copied \(selectedIDs.count) image items. Select a destination and paste."
        } catch { self.error = String(describing: error) }
    }

    func pasteItems(from pasteboard: NSPasteboard = .general, into destination: UInt32? = nil) {
        if volume == nil {
            if readOnlyVolume is PascalVolume {
                guard canEditPascalFiles else { return }
                if let data = pasteboard.data(forType: ImageClipboard.type) {
                    guard data.count <= 2 * HFSVolume.maximumImageSize else {
                        error = "Copied items exceed the supported clipboard size."
                        return
                    }
                    importPascalCopiedItems {
                        try PropertyListDecoder().decode(ImageClipboard.self, from: data).items
                    }
                } else if let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                                            options: [.urlReadingFileURLsOnly: true]) as? [URL],
                          !urls.isEmpty {
                    _ = insertFiles(urls)
                } else {
                    error = "The clipboard does not contain MacFloppy items or Finder files."
                }
                return
            }
            guard canEditLisaDesktop else { return }
            do {
                let snapshots: [LisaDocumentSnapshot]
                if let data = pasteboard.data(forType: LisaClipboard.type) {
                    snapshots = try LisaClipboard.decode(data).items
                } else if let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                                            options: [.urlReadingFileURLsOnly: true]) as? [URL],
                          !urls.isEmpty {
                    snapshots = try Self.readLisaPackages(urls)
                } else {
                    throw MediaError.message("The clipboard does not contain Lisa Office documents or packages.")
                }
                guard let target = lisaPasteDestination else {
                    throw MediaError.message("Select one Office container, or clear the selection to paste on the disk.")
                }
                importLisaDocuments(snapshots, into: target)
            } catch { self.error = String(describing: error) }
            return
        }
        guard canInsertFiles else { return }
        guard destination != nil || selectedIDs.count <= 1 else {
            error = "Select one destination folder, or clear the selection to paste at the disk root."
            return
        }
        let target = destination ?? insertionDirectory?.id ?? 2
        if let data = pasteboard.data(forType: ImageClipboard.type) {
            guard data.count <= 2 * HFSVolume.maximumImageSize else {
                error = "Copied items exceed the supported clipboard size."
                return
            }
            importCopiedItems(into: target) {
                try PropertyListDecoder().decode(ImageClipboard.self, from: data).items
            }
        } else if let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                                    options: [.urlReadingFileURLsOnly: true]) as? [URL],
                  !urls.isEmpty {
            insertFiles(urls, directoryID: target)
        } else {
            error = "The clipboard does not contain MacFloppy items or Finder files."
        }
    }

    nonisolated static func readLisaPackages(_ urls: [URL]) throws -> [LisaDocumentSnapshot] {
        var result: [LisaDocumentSnapshot] = []
        var totalBytes = 0
        for url in urls {
            guard url.isFileURL, url.pathExtension.lowercased() == "macfloppylisa" else {
                throw MediaError.message("Only MacFloppy Lisa document packages can be restored.")
            }
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true, let size = values.fileSize else {
                throw MediaError.message("A Lisa document package must be a regular file.")
            }
            guard size <= LisaClipboard.maximumBytes - totalBytes else {
                throw MediaError.message("Lisa document package is too large.")
            }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: LisaClipboard.maximumBytes - totalBytes + 1) ?? Data()
            guard data.count <= LisaClipboard.maximumBytes - totalBytes else {
                throw MediaError.message("Lisa document packages are too large.")
            }
            totalBytes += data.count
            result.append(contentsOf: try LisaClipboard.decode(data).items)
        }
        return result
    }

    var lisaPasteDestination: Int? {
        guard let desktop = lisaDesktopVolume, selectedReadOnlyIDs.count <= 1 else { return nil }
        guard let id = selectedReadOnlyIDs.first else { return desktop.diskEntryID }
        guard let entry = desktop.entries.first(where: { $0.id == id }) else { return nil }
        if let icon = desktop.icons[id], case .document = icon { return entry.parentID }
        return entry.isDirectory ? id : entry.parentID
    }

    func importLisaDocuments(_ items: [LisaDocumentSnapshot], into destination: Int) {
        guard canEditLisaDesktop, let image = lisaImageData, !items.isEmpty else { return }
        busy = true
        Task {
            do {
                let result = try await Task.detached {
                    let staged = try LisaVolume.addingDesktopDocuments(items, to: image, parentEntryID: destination)
                    let volume = try LisaVolume(data: staged)
                    guard let desktop = try LisaDesktopVolume(volume: volume) else {
                        throw LisaError.invalid("missing Office Desktop after copying")
                    }
                    return (staged, volume, desktop)
                }.value
                applyLisaImage(result.0, volume: result.1, desktop: result.2)
                status = "Copied \(items.count) Office documents in memory. Use Save or Save As to keep the change."
            } catch { self.error = String(describing: error) }
            busy = false
        }
    }

    func importCopiedItems(into destination: UInt32, loading items: @escaping @Sendable () throws -> [HFSCopiedItem]) {
        guard canInsertFiles, let volume else { return }
        busy = true
        Task {
            do {
                let result = try await Task.detached {
                    let staged = try volume.addingCopiedItems(items(), to: destination)
                    let image = try HFSVolume(data: staged).synchronizingFinderDesktop(after: volume)
                    let copy = try HFSVolume(data: image)
                    return (image, copy, ImageIconCatalog(volume: copy))
                }.value
                applyCopiedImage(result.0, volume: result.1, catalog: result.2, destination: destination)
            } catch { self.error = String(describing: error) }
            busy = false
        }
    }

    func importPascalCopiedItems(loading items: @escaping @Sendable () throws -> [HFSCopiedItem]) {
        guard canEditPascalFiles, let pascal = readOnlyVolume as? PascalVolume else { return }
        busy = true
        Task {
            do {
                let result = try await Task.detached {
                    let image = try pascal.addingCopiedItems(items())
                    return (image, try PascalVolume(data: image))
                }.value
                applyPascalImage(result.0, volume: result.1)
                status = "Pasted files into the Pascal image in memory. Use Save or Save As to keep the change."
            } catch { self.error = String(describing: error) }
            busy = false
        }
    }
}
