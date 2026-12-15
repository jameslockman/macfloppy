import AppKit
import SwiftUI
import UniformTypeIdentifiers
import HFSCore
import FloppyIO

struct ImageDragPayload: Codable, Sendable {
    static let type = "com.jameslockman.macfloppy.catalog-item"
    let documentID: UUID
    let itemID: UInt32
    var copiedItem: HFSCopiedItem? = nil
    var ancestorIDs: [UInt32] = []

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 2 * HFSVolume.maximumImageSize else {
            throw MediaError.message("Dragged items exceed the supported size.")
        }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

final class ImageFilePromise: NSFilePromiseProvider {
    let payloadData: Data

    init(entry: HFSEntry, delegate: ImagePromiseWriter, payloadData: Data) {
        self.payloadData = payloadData
        super.init()
        fileType = entry.isDirectory ? UTType.folder.identifier : UTType.data.identifier
        self.delegate = delegate
        userInfo = delegate
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + [NSPasteboard.PasteboardType(ImageDragPayload.type)]
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type.rawValue == ImageDragPayload.type { return payloadData }
        return super.pasteboardPropertyList(forType: type)
    }
}

final class ImagePromiseWriter: NSObject, NSFilePromiseProviderDelegate, Sendable {
    let volume: HFSVolume
    let entry: HFSEntry

    init(volume: HFSVolume, entry: HFSEntry) {
        self.volume = volume
        self.entry = entry
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        HFSExport.nativeName(for: entry)
    }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                                        completionHandler: @escaping (Error?) -> Void) {
        do {
            try HFSExport.exportItem(volume, id: entry.id, to: url)
            completionHandler(nil)
        } catch { completionHandler(error) }
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        OperationQueue()
    }
}

final class ReadOnlyPromiseWriter: NSObject, NSFilePromiseProviderDelegate, Sendable {
    let volume: any ReadOnlyDiskVolume
    let entry: ReadOnlyEntry

    init(volume: any ReadOnlyDiskVolume, entry: ReadOnlyEntry) {
        self.volume = volume
        self.entry = entry
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        ReadOnlyExport.nativeName(for: entry)
    }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                                        completionHandler: @escaping (Error?) -> Void) {
        do {
            try ReadOnlyExport.exportItem(volume, id: entry.id, to: url)
            completionHandler(nil)
        } catch { completionHandler(error) }
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        OperationQueue()
    }
}

extension Model {
    func imageDragOperation(for pasteboard: NSPasteboard) -> NSDragOperation {
        let type = NSPasteboard.PasteboardType(ImageDragPayload.type)
        guard let items = pasteboard.pasteboardItems, !items.isEmpty else { return [] }
        let payloads = items.compactMap { item in
            item.data(forType: type).flatMap { try? ImageDragPayload.decode($0) }
        }
        guard payloads.count == items.count,
              Set(payloads.map(\.documentID)).count == 1 else { return [] }
        if payloads[0].documentID == documentID { return canEditFolders ? .move : [] }
        return payloads.allSatisfy { $0.copiedItem != nil } ? .copy : []
    }

    func receiveImagePayloads(_ payloads: [ImageDragPayload], into destination: UInt32) throws {
        guard !payloads.isEmpty, Set(payloads.map(\.documentID)).count == 1,
              Set(payloads.map(\.itemID)).count == payloads.count else {
            throw MediaError.message("Drop must contain distinct items from one image.")
        }
        if payloads[0].documentID == documentID {
            moveItems(payloads.map(\.itemID), to: destination)
        } else {
            let selected = Set(payloads.map(\.itemID))
            let roots = payloads.filter { selected.isDisjoint(with: $0.ancestorIDs) }
            let copies = try roots.map { payload in
                guard let item = payload.copiedItem else {
                    throw MediaError.message("The drag does not contain a file snapshot. Start a new drag from the source window.")
                }
                return item
            }
            importCopiedItems(into: destination) { copies }
        }
    }

    func receivePasteboard(_ pasteboard: NSPasteboard, into destination: UInt32) -> Bool {
        guard canInsertFiles else { return false }
        let type = NSPasteboard.PasteboardType(ImageDragPayload.type)
        if pasteboard.availableType(from: [type]) != nil {
            do {
                let items = pasteboard.pasteboardItems ?? []
                guard !items.isEmpty else { throw MediaError.message("The drag contains no image items.") }
                var payloads: [ImageDragPayload] = []
                var totalBytes = 0
                for item in items {
                    guard let data = item.data(forType: type) else {
                        throw MediaError.message("Cannot mix image items and Finder files in one drop.")
                    }
                    totalBytes += data.count
                    guard totalBytes <= 2 * HFSVolume.maximumImageSize else {
                        throw MediaError.message("Dragged items exceed the supported size.")
                    }
                    payloads.append(try ImageDragPayload.decode(data))
                }
                try receiveImagePayloads(payloads, into: destination)
                return true
            } catch {
                self.error = String(describing: error)
                return false
            }
        }
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                                options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }
        return insertFiles(urls, directoryID: destination)
    }
}
