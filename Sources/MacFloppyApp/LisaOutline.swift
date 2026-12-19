import AppKit
import os
import SwiftUI
import UniformTypeIdentifiers
import HFSCore
import FloppyIO

struct ReadOnlyOutline: NSViewRepresentable {
    @ObservedObject var model: Model
    let volume: any ReadOnlyDiskVolume

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = LisaOutlineView()
        outline.model = model
        outline.delegate = context.coordinator
        outline.dataSource = context.coordinator
        outline.allowsMultipleSelection = true
        outline.allowsEmptySelection = true
        outline.rowHeight = 28
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        let name = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        name.title = "Name"
        name.width = 360
        name.minWidth = 160
        outline.addTableColumn(name)
        outline.outlineTableColumn = name
        let size = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("size"))
        size.title = "Data bytes"
        size.width = 100
        outline.addTableColumn(size)
        outline.setDraggingSourceOperationMask(.copy, forLocal: true)
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.registerForDraggedTypes([LisaClipboard.type, .fileURL])
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.documentView = outline
        context.coordinator.outline = outline
        return scroll
    }

    @MainActor
    final class LisaOutlineView: NSOutlineView {
        weak var model: Model?

        @objc func copy(_ sender: Any?) { model?.copySelection() }
        @objc func paste(_ sender: Any?) { model?.pasteItems() }
        @objc func delete(_ sender: Any?) { model?.deleteSelection() }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if event.type == .keyDown, event.keyCode == 51,
               event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
               window?.firstResponder === self, model?.canDeleteSelection == true {
                delete(nil)
                return true
            }
            return super.performKeyEquivalent(with: event)
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let row = row(at: convert(event.locationInWindow, from: nil))
            if row >= 0, !selectedRowIndexes.contains(row) {
                selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
            let menu = NSMenu()
            menu.autoenablesItems = false
            for (title, action, enabled) in [
                ("Copy", #selector(copy(_:)), model?.canCopySelection == true),
                ("Paste", #selector(paste(_:)), model?.canEditLisaDesktop == true || model?.canEditPascalFiles == true),
                ("Delete...", #selector(delete(_:)), model?.canDeleteSelection == true)
            ] {
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                item.target = self
                item.isEnabled = enabled
                menu.addItem(item)
            }
            return menu
        }
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(volume: volume)
    }

    final class Node: NSObject {
        let entry: ReadOnlyEntry
        init(_ entry: ReadOnlyEntry) { self.entry = entry }
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        let model: Model
        weak var outline: NSOutlineView?
        var nodes: [Int: Node] = [:]
        private var groups: [Int: [Node]] = [:]
        private var applicationImages: [Int: NSImage] = [:]
        private var displayedDocument: UUID?
        private var displayedDesktop = false
        private var volume: (any ReadOnlyDiskVolume)?
        private var suppressSelection = false
        private let lisaIconCache: LisaApplicationIconCache
        private static let logger = Logger(
            subsystem: Bundle.main.bundleIdentifier ?? "MacFloppy",
            category: "LisaApplicationIcons"
        )

        init(model: Model, lisaIconCache: LisaApplicationIconCache = .shared) {
            self.model = model
            self.lisaIconCache = lisaIconCache
        }

        func update(volume: any ReadOnlyDiskVolume) {
            guard let outline else { return }
            let isDesktop = volume is LisaDesktopVolume
            if displayedDocument != model.documentID || displayedDesktop != isDesktop {
                let singleObjectIDs = (volume as? LisaDesktopVolume)?.singleObjectIDs ?? []
                let all = volume.entries
                    .filter { !singleObjectIDs.contains($0.parentID) }
                    .map(Node.init)
                nodes = Dictionary(uniqueKeysWithValues: all.map { ($0.entry.id, $0) })
                groups = Dictionary(grouping: all, by: { $0.entry.parentID })
                self.volume = volume
                applicationImages = [:]
                if let desktop = volume as? LisaDesktopVolume {
                    loadApplicationImages(from: desktop)
                }
                displayedDocument = model.documentID
                displayedDesktop = isDesktop
                suppressSelection = true
                outline.reloadData()
                suppressSelection = false
            }
            let rows = IndexSet(model.selectedReadOnlyIDs.compactMap { nodes[$0] }
                .map { outline.row(forItem: $0) }.filter { $0 >= 0 })
            if outline.selectedRowIndexes != rows {
                suppressSelection = true
                outline.selectRowIndexes(rows, byExtendingSelection: false)
                suppressSelection = false
            }
        }

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            groups[(item as? Node)?.entry.id ?? 0, default: []].count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            groups[(item as? Node)?.entry.id ?? 0, default: []][index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            guard let node = item as? Node else { return false }
            if let desktop = volume as? LisaDesktopVolume,
               desktop.singleObjectIDs.contains(node.entry.id) {
                return false
            }
            return node.entry.isDirectory
        }

        private func loadApplicationImages(from desktop: LisaDesktopVolume) {
            for entry in desktop.entries where desktop.icons[entry.id] == .tool {
                var iconData: Data?
                do {
                    iconData = try desktop.applicationIconData(for: entry.id)
                } catch {
                    Self.logger.error("Could not read Lisa application icon: \(String(describing: error), privacy: .public)")
                }

                if let iconData, let image = image(from: iconData) {
                    applicationImages[entry.id] = image
                    do {
                        try lisaIconCache.store(iconData, forApplication: entry.name)
                    } catch {
                        Self.logger.error("Could not cache Lisa application icon: \(String(describing: error), privacy: .public)")
                    }
                    continue
                }

                do {
                    guard let cachedData = try lisaIconCache.data(forApplication: entry.name) else { continue }
                    if let image = image(from: cachedData) {
                        applicationImages[entry.id] = image
                    }
                } catch {
                    Self.logger.error("Could not read cached Lisa application icon: \(String(describing: error), privacy: .public)")
                }
            }
        }

        private func image(from data: Data) -> NSImage? {
            do {
                let bitmap = try LisaApplicationIconDecoder.decode(data)
                guard let representation = NSBitmapImageRep(
                    bitmapDataPlanes: nil,
                    pixelsWide: bitmap.width,
                    pixelsHigh: bitmap.height,
                    bitsPerSample: 8,
                    samplesPerPixel: 4,
                    hasAlpha: true,
                    isPlanar: false,
                    colorSpaceName: .deviceRGB,
                    bytesPerRow: bitmap.width * 4,
                    bitsPerPixel: 32
                ), let destination = representation.bitmapData else {
                    Self.logger.error("Could not allocate a bitmap for a Lisa application icon.")
                    return nil
                }
                let pixels = [UInt8](bitmap.rgba)
                guard pixels.count == bitmap.width * bitmap.height * 4 else {
                    Self.logger.error("Lisa application icon decoder returned an invalid pixel buffer.")
                    return nil
                }
                for index in pixels.indices {
                    destination[index] = pixels[index]
                }
                let image = NSImage(size: NSSize(width: bitmap.width, height: bitmap.height))
                image.addRepresentation(representation)
                return image
            } catch {
                Self.logger.error("Could not decode Lisa application icon: \(String(describing: error), privacy: .public)")
                return nil
            }
        }

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let node = item as? Node, let column = tableColumn else { return nil }
            let cell = ImageOutlineCell()
            let field = NSTextField(labelWithString: "")
            field.lineBreakMode = .byTruncatingTail
            field.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(field)
            cell.textField = field
            if column.identifier.rawValue == "name" {
                field.stringValue = node.entry.isExtractable
                    ? node.entry.name : "\(node.entry.name) (no backing file)"
                if !node.entry.isExtractable { field.textColor = .secondaryLabelColor }
                let icon = NSImageView()
                let description = node.entry.typeDescription
                icon.image = applicationImages[node.entry.id]
                    ?? NSImage(systemSymbolName: symbolName(for: node.entry),
                               accessibilityDescription: description)
                icon.imageScaling = .scaleProportionallyDown
                icon.setAccessibilityLabel(description)
                field.setAccessibilityHelp(description)
                cell.toolTip = description
                cell.imageView = icon
                icon.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(icon)
                NSLayoutConstraint.activate([
                    icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                    icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    icon.widthAnchor.constraint(equalToConstant: 24),
                    icon.heightAnchor.constraint(equalToConstant: 24),
                    field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5)
                ])
            } else {
                field.stringValue = node.entry.isDirectory ? ""
                    : node.entry.isExtractable ? String(node.entry.size) : "—"
                field.alignment = .right
                field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 3).isActive = true
            }
            NSLayoutConstraint.activate([
                field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -3),
                field.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            return cell
        }

        func symbolName(for entry: ReadOnlyEntry) -> String {
            guard let desktop = volume as? LisaDesktopVolume, let icon = desktop.icons[entry.id] else {
                return entry.isDirectory ? "folder" : "doc"
            }
            switch icon {
            case .document(let tool, let stationery):
                return tool.map(symbolName(for:)) ?? (stationery ? "doc.on.doc" : "doc")
            case .folder: return "folder"
            case .clipboard: return "clipboard"
            case .wastebasket: return "trash"
            case .printer: return "printer"
            case .calculator: return "plus.forwardslash.minus"
            case .computer: return "desktopcomputer"
            case .tray: return "tray"
            case .clock: return "clock"
            case .letter: return "envelope"
            case .tool: return desktop.standardToolIcons[entry.id].map(symbolName(for:)) ?? "app"
            case .disk: return "externaldrive"
            case .slot: return "tray"
            case .object: return entry.isDirectory ? "folder" : "doc"
            }
        }

        private func symbolName(for tool: LisaDesktopToolIcon) -> String {
            switch tool {
            case .write: return "doc.text"
            case .graph: return "chart.bar"
            case .calc: return "tablecells"
            case .draw: return "pencil.tip"
            case .list: return "list.bullet"
            case .project: return "list.bullet.rectangle"
            case .terminal: return "terminal"
            }
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !suppressSelection, let outline else { return }
            model.selectedReadOnlyIDs = Set(outline.selectedRowIndexes.compactMap {
                (outline.item(atRow: $0) as? Node)?.entry.id
            })
        }

        func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
            guard let node = item as? Node, let volume, !model.busy,
                  displayedDocument == model.documentID else { return nil }
            var parent = node.entry.parentID
            while parent != 0 {
                if model.selectedReadOnlyIDs.contains(parent) && model.selectedReadOnlyIDs.contains(node.entry.id) {
                    return nil
                }
                guard let ancestor = nodes[parent] else {
                    model.error = "Invalid directory hierarchy."
                    return nil
                }
                parent = ancestor.entry.parentID
            }
            if let desktop = volume as? LisaDesktopVolume, model.canEditLisaDesktop,
               let icon = desktop.icons[node.entry.id], case .document = icon,
               let image = model.lisaImageData {
                do {
                    let snapshot = try LisaVolume.snapshotDesktopDocument(in: image, entryID: node.entry.id)
                    let encoder = PropertyListEncoder()
                    encoder.outputFormat = .binary
                    let payload = try encoder.encode(LisaClipboard(items: [snapshot]))
                    return LisaFilePromise(writer: LisaPromiseWriter(volume: desktop, entry: node.entry,
                                                                    snapshot: snapshot), payload: payload)
                } catch {
                    model.error = String(describing: error)
                    return nil
                }
            }
            if let pascal = volume as? PascalVolume, let itemID = UInt32(exactly: node.entry.id) {
                do {
                    let copiedItem = try pascal.copiedItems(ids: [node.entry.id]).first
                    let payload = try JSONEncoder().encode(
                        ImageDragPayload(documentID: model.documentID, itemID: itemID,
                                         copiedItem: copiedItem, ancestorIDs: [])
                    )
                    let writer = ReadOnlyPromiseWriter(volume: pascal, entry: node.entry)
                    return ReadOnlyImageFilePromise(entry: node.entry, delegate: writer, payloadData: payload)
                } catch {
                    model.error = String(describing: error)
                    return nil
                }
            }
            guard node.entry.isExtractable else { return nil }
            let writer = ReadOnlyPromiseWriter(volume: volume, entry: node.entry)
            let type = node.entry.isDirectory ? UTType.folder.identifier : UTType.data.identifier
            let promise = NSFilePromiseProvider(fileType: type, delegate: writer)
            promise.userInfo = writer
            return promise
        }

        func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo,
                         proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
            if model.canEditPascalFiles {
                outlineView.setDropItem(nil, dropChildIndex: NSOutlineViewDropOnItemIndex)
                let pasteboard = info.draggingPasteboard
                if pasteboard.availableType(from: [NSPasteboard.PasteboardType(ImageDragPayload.type)]) != nil {
                    return model.imageDragOperation(for: pasteboard)
                }
                return pasteboard.canReadObject(forClasses: [NSURL.self],
                                                options: [.urlReadingFileURLsOnly: true]) ? .copy : []
            }
            guard model.canEditLisaDesktop, let target = dropTarget(outlineView, info: info) else { return [] }
            outlineView.setDropItem(nodes[target], dropChildIndex: NSOutlineViewDropOnItemIndex)
            let pasteboard = info.draggingPasteboard
            if pasteboard.availableType(from: [LisaClipboard.type]) != nil { return .copy }
            guard let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                                    options: [.urlReadingFileURLsOnly: true]) as? [URL],
                  !urls.isEmpty, urls.allSatisfy({ $0.pathExtension.lowercased() == "macfloppylisa" }) else { return [] }
            return .copy
        }

        private func dropTarget(_ outlineView: NSOutlineView, info: NSDraggingInfo) -> Int? {
            guard let desktop = model.lisaDesktopVolume else { return nil }
            let row = outlineView.row(at: outlineView.convert(info.draggingLocation, from: nil))
            guard row >= 0, let node = outlineView.item(atRow: row) as? Node else { return desktop.diskEntryID }
            if let icon = desktop.icons[node.entry.id], case .document = icon { return node.entry.parentID }
            return node.entry.isDirectory ? node.entry.id : node.entry.parentID
        }

        func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo,
                         item: Any?, childIndex index: Int) -> Bool {
            if model.canEditPascalFiles {
                return model.receivePasteboard(info.draggingPasteboard, into: 2)
            }
            guard model.canEditLisaDesktop,
                  let target = (item as? Node)?.entry.id ?? model.lisaDesktopVolume?.diskEntryID else { return false }
            do {
                let pasteboard = info.draggingPasteboard
                let items: [LisaDocumentSnapshot]
                if pasteboard.availableType(from: [LisaClipboard.type]) != nil {
                    let entries = pasteboard.pasteboardItems ?? []
                    guard !entries.isEmpty else { throw MediaError.message("The drag contains no Lisa documents.") }
                    var total = 0
                    items = try entries.flatMap { item in
                        guard let data = item.data(forType: LisaClipboard.type) else {
                            throw MediaError.message("Cannot mix Lisa documents and other items in a drop.")
                        }
                        total += data.count
                        guard total <= 2 * HFSVolume.maximumImageSize else {
                            throw MediaError.message("Dragged documents exceed the supported size.")
                        }
                        return try LisaClipboard.decode(data).items
                    }
                } else {
                    guard let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                                           options: [.urlReadingFileURLsOnly: true]) as? [URL],
                          !urls.isEmpty else { return false }
                    items = try Model.readLisaPackages(urls)
                }
                model.importLisaDocuments(items, into: target)
                return true
            } catch {
                model.error = String(describing: error)
                return false
            }
        }
    }
}
