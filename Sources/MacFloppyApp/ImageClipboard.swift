import AppKit
import HFSCore
import FloppyIO

private struct ImageClipboard: Codable {
    static let type = NSPasteboard.PasteboardType("com.jameslockman.macfloppy.copy")
    let items: [HFSCopiedItem]
}

extension Model {
    func copySelection(to pasteboard: NSPasteboard = .general) {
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
}
