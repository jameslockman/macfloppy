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

final class ReadOnlyImageFilePromise: NSFilePromiseProvider {
    let payloadData: Data

    init(entry: ReadOnlyEntry, delegate: ReadOnlyPromiseWriter, payloadData: Data) {
        self.payloadData = payloadData
        super.init()
        fileType = UTType.data.identifier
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

enum LisaExportChoice: Equatable {
    case raw, package, cancel
}

final class LisaPromiseWriter: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    let volume: LisaDesktopVolume
    let entry: ReadOnlyEntry
    let snapshot: LisaDocumentSnapshot
    private let lock = NSLock()
    private var choice: LisaExportChoice?
    let choose: @MainActor @Sendable (Bool) -> LisaExportChoice

    init(volume: LisaDesktopVolume, entry: ReadOnlyEntry, snapshot: LisaDocumentSnapshot,
         choose: @escaping @MainActor @Sendable (Bool) -> LisaExportChoice = { rawAvailable in
             let alert = NSAlert()
             alert.messageText = "Export Office document"
             alert.informativeText = rawAvailable
                 ? "Export the raw file for inspection, or a MacFloppy package to restore the complete document later."
                 : "This document has no single backing file. Export a MacFloppy package to preserve it."
             alert.addButton(withTitle: "MacFloppy Package")
             if rawAvailable { alert.addButton(withTitle: "Raw File") }
             alert.addButton(withTitle: "Cancel")
             let response = alert.runModal()
             if response == .alertFirstButtonReturn { return .package }
             if rawAvailable && response == .alertSecondButtonReturn { return .raw }
             return .cancel
         }) {
        self.volume = volume
        self.entry = entry
        self.snapshot = snapshot
        self.choose = choose
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        lock.lock()
        let current = choice
        lock.unlock()
        let selected: LisaExportChoice
        if let current { selected = current }
        else {
            let rawAvailable = entry.isExtractable && !entry.isDirectory
            selected = Thread.isMainThread
                ? MainActor.assumeIsolated { choose(rawAvailable) }
                : DispatchQueue.main.sync { choose(rawAvailable) }
            lock.lock()
            choice = selected
            lock.unlock()
        }
        let name = ReadOnlyExport.nativeName(for: entry)
        return selected == .package ? "\(name).macfloppylisa" : name
    }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                                         completionHandler: @escaping (Error?) -> Void) {
        lock.lock()
        let selected = choice
        lock.unlock()
        do {
            switch selected {
            case .raw:
                try ReadOnlyExport.exportItem(volume, id: entry.id, to: url)
            case .package:
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                try encoder.encode(LisaClipboard(items: [snapshot])).write(to: url, options: .withoutOverwriting)
            case .cancel, nil:
                throw CocoaError(.userCancelled)
            }
            completionHandler(nil)
        } catch { completionHandler(error) }
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        OperationQueue()
    }
}

final class LisaFilePromise: NSFilePromiseProvider {
    let payload: Data

    init(writer: LisaPromiseWriter, payload: Data) {
        self.payload = payload
        super.init()
        fileType = UTType.data.identifier
        delegate = writer
        userInfo = writer
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + [LisaClipboard.type]
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type == LisaClipboard.type { return payload }
        return super.pasteboardPropertyList(forType: type)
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
        if payloads[0].documentID == documentID {
            return canEditFolders ? .move : (canEditPascalFiles ? .copy : [])
        }
        return payloads.allSatisfy { $0.copiedItem != nil } ? .copy : []
    }

    func receiveImagePayloads(_ payloads: [ImageDragPayload], into destination: UInt32) throws {
        guard !payloads.isEmpty, Set(payloads.map(\.documentID)).count == 1,
              Set(payloads.map(\.itemID)).count == payloads.count else {
            throw MediaError.message("Drop must contain distinct items from one image.")
        }
        if payloads[0].documentID == documentID {
            if readOnlyVolume is PascalVolume {
                let selected = Set(payloads.map(\.itemID))
                let roots = payloads.filter { selected.isDisjoint(with: $0.ancestorIDs) }
                let copies = try roots.map { payload -> HFSCopiedItem in
                    guard let item = payload.copiedItem else {
                        throw MediaError.message("The drag does not contain a file snapshot. Start a new drag from the source window.")
                    }
                    return item
                }
                importPascalCopiedItems { copies }
            } else {
                moveItems(payloads.map(\.itemID), to: destination)
            }
        } else {
            let selected = Set(payloads.map(\.itemID))
            let roots = payloads.filter { selected.isDisjoint(with: $0.ancestorIDs) }
            let copies = try roots.map { payload in
                guard let item = payload.copiedItem else {
                    throw MediaError.message("The drag does not contain a file snapshot. Start a new drag from the source window.")
                }
                return item
            }
            if readOnlyVolume is PascalVolume {
                importPascalCopiedItems { copies }
            } else {
                importCopiedItems(into: destination) { copies }
            }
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
