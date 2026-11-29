import AppKit
import SwiftUI
import UniformTypeIdentifiers
import HFSCore
import FloppyIO

struct ImageOutline: NSViewRepresentable {
    @ObservedObject var model: Model
    let volume: HFSVolume

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = ImageOutlineView()
        outline.delegate = context.coordinator
        outline.dataSource = context.coordinator
        outline.actionCoordinator = context.coordinator
        outline.allowsMultipleSelection = true
        outline.allowsEmptySelection = true
        outline.rowHeight = 28
        outline.usesAlternatingRowBackgroundColors = false
        outline.autoresizingMask = [.width]
        outline.registerForDraggedTypes([NSPasteboard.PasteboardType(ImageDragPayload.type), .fileURL])
        outline.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        Self.configureColumns(outline)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.documentView = outline
        context.coordinator.outline = outline
        return scroll
    }

    static func configureColumns(_ outline: NSOutlineView) {
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        for (id, title, width) in [("name", "Name", 360.0), ("type", "Type", 70),
                                    ("creator", "Creator", 70), ("id", "ID", 55),
                                    ("parent", "Parent", 55), ("data", "Data bytes", 90),
                                    ("resource", "Resource bytes", 110)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.minWidth = id == "name" ? 160 : 45
            column.resizingMask = id == "name" ? [.autoresizingMask, .userResizingMask] : []
            outline.addTableColumn(column)
            if id == "name" { outline.outlineTableColumn = column }
        }
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(volume: volume)
    }

    final class Node: NSObject {
        let entry: HFSEntry
        init(_ entry: HFSEntry) { self.entry = entry }
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextFieldDelegate {
        let model: Model
        weak var outline: NSOutlineView?
        var groups: [UInt32: [Node]] = [:]
        var nodes: [UInt32: Node] = [:]
        private var displayedVolume: HFSVolume?
        private var suppressSelection = false
        private weak var editingField: NSTextField?
        private var cancellingEdit = false

        init(model: Model) { self.model = model }

        func update(volume: HFSVolume) {
            guard let outline else { return }
            if displayedVolume?.sectorData != volume.sectorData {
                let expanded = nodes.values.filter { outline.isItemExpanded($0) }.map { $0.entry.id }
                let all = volume.entries.filter { $0.id != 2 }.map(Node.init)
                let changedParents = Set(all.compactMap { node -> UInt32? in
                    guard displayedVolume != nil else { return nil }
                    guard let old = nodes[node.entry.id] else { return node.entry.parentID }
                    return old.entry.parentID != node.entry.parentID ? node.entry.parentID : nil
                })
                nodes = Dictionary(uniqueKeysWithValues: all.map { ($0.entry.id, $0) })
                groups = Dictionary(grouping: all, by: { $0.entry.parentID })
                displayedVolume = volume
                suppressSelection = true
                outline.reloadData()
                for id in Set(expanded).union(changedParents) {
                    if let node = nodes[id] { outline.expandItem(node) }
                }
                suppressSelection = false
            }
            let rows = IndexSet(model.selectedIDs.compactMap { nodes[$0] }.map { outline.row(forItem: $0) }.filter { $0 >= 0 })
            if outline.selectedRowIndexes != rows {
                suppressSelection = true
                outline.selectRowIndexes(rows, byExtendingSelection: false)
                suppressSelection = false
            }
        }

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            groups[(item as? Node)?.entry.id ?? 2, default: []].count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            groups[(item as? Node)?.entry.id ?? 2, default: []][index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            (item as? Node)?.entry.isDirectory == true
        }

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let node = item as? Node, let column = tableColumn else { return nil }
            let entry = node.entry
            let cell = ImageOutlineCell()
            let field = NSTextField(labelWithString: "")
            field.lineBreakMode = .byTruncatingTail
            field.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(field)
            cell.textField = field
            let key = column.identifier.rawValue
            switch key {
            case "name":
                field.stringValue = entry.name
                field.tag = Int(entry.id)
                field.delegate = self
                let icon = NSImageView()
                icon.image = model.icons[entry.id] ?? NSImage(systemSymbolName: entry.isDirectory ? "folder" : "doc",
                                                               accessibilityDescription: nil)
                icon.imageScaling = .scaleProportionallyUpOrDown
                icon.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(icon)
                NSLayoutConstraint.activate([
                    icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                    icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    icon.widthAnchor.constraint(equalToConstant: 24), icon.heightAnchor.constraint(equalToConstant: 24),
                    field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5)
                ])
            case "type": field.stringValue = entry.fileTypeName
            case "creator": field.stringValue = entry.creatorName
            case "id": field.stringValue = String(entry.id)
            case "parent": field.stringValue = String(entry.parentID)
            case "data": field.stringValue = String(entry.dataSize)
            case "resource": field.stringValue = String(entry.resourceSize)
            default: return nil
            }
            if key != "name" {
                field.alignment = .right
                field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 3).isActive = true
            }
            NSLayoutConstraint.activate([
                field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -3),
                field.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            return cell
        }

        func beginEditingName(at row: Int) {
            guard let outline, model.canEditFolders, model.selectedIDs.count == 1,
                  let node = outline.item(atRow: row) as? Node,
                  model.selectedIDs.contains(node.entry.id),
                  !node.entry.isLocked,
                  let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTableCellView,
                  let field = cell.textField else { return }
            editingField = field
            field.isEditable = true
            field.isSelectable = true
            field.isBezeled = true
            field.drawsBackground = true
            field.selectText(nil)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField, field === editingField else { return }
            editingField = nil
            let cancelled = cancellingEdit || (notification.userInfo?["NSTextMovement"] as? Int) == NSCancelTextMovement
            cancellingEdit = false
            let id = UInt32(field.tag)
            let name = field.stringValue
            guard let original = nodes[id]?.entry.name else { return }
            field.isEditable = false
            field.isSelectable = false
            field.isBezeled = false
            field.drawsBackground = false
            field.stringValue = original
            if !cancelled && name != original { model.changeItem(id, name: name) }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard control === editingField, commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            cancellingEdit = true
            control.window?.makeFirstResponder(outline)
            return true
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !suppressSelection, let outline else { return }
            model.selection = (outline.item(atRow: outline.selectedRow) as? Node)?.entry.id
            model.selectedIDs = Set(outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? Node)?.entry.id })
        }

        func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
            guard let node = item as? Node, let volume = model.volume, !model.busy else { return nil }
            do {
                var ancestors: [UInt32] = []
                var parent = node.entry.parentID
                while parent != 2 {
                    ancestors.append(parent)
                    parent = try volume.entry(id: parent).parentID
                }
                let snapshot = try volume.copiedItems(ids: [node.entry.id]).first
                let payload = try JSONEncoder().encode(ImageDragPayload(documentID: model.documentID, itemID: node.entry.id,
                                                                        copiedItem: snapshot, ancestorIDs: ancestors))
                let writer = ImagePromiseWriter(volume: volume, entry: node.entry)
                return ImageFilePromise(entry: node.entry, delegate: writer, payloadData: payload)
            } catch {
                model.error = String(describing: error)
                return nil
            }
        }

        func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo,
                         proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
            guard model.canInsertFiles else { return [] }
            let target = folderDropTarget(in: outlineView,
                                          at: outlineView.convert(info.draggingLocation, from: nil))
            outlineView.setDropItem(target, dropChildIndex: NSOutlineViewDropOnItemIndex)
            let pasteboard = info.draggingPasteboard
            if pasteboard.availableType(from: [NSPasteboard.PasteboardType(ImageDragPayload.type)]) != nil {
                return model.imageDragOperation(for: pasteboard)
            }
            return pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ? .copy : []
        }

        func folderDropTarget(in outlineView: NSOutlineView, at point: NSPoint) -> Node? {
            let row = outlineView.row(at: point)
            guard row >= 0, let node = outlineView.item(atRow: row) as? Node,
                  node.entry.isDirectory else { return nil }
            return node
        }

        func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo,
                         item: Any?, childIndex index: Int) -> Bool {
            let target = (item as? Node)?.entry.id ?? 2
            return model.receivePasteboard(info.draggingPasteboard, into: target)
        }

        func menu(for row: Int) -> NSMenu {
            let menu = NSMenu()
            menu.autoenablesItems = false
            let node = outline?.item(atRow: row) as? Node
            if let node, !model.selectedIDs.contains(node.entry.id) {
                model.selection = node.entry.id
                if row >= 0 { outline?.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
            }
            for (title, action) in [("New folder...", #selector(newFolder)),
                                    ("Copy", #selector(copyItems)),
                                    ("Paste", #selector(pasteItems)),
                                    ("Replace data fork...", #selector(replaceDataFork)),
                                    ("Replace resource fork...", #selector(replaceResourceFork)),
                                    ("Rename...", #selector(renameItem)),
                                    ("Move to folder...", #selector(moveItem)),
                                    ("Delete...", #selector(deleteItem))] {
                if node == nil && title != "New folder..." && title != "Paste" { continue }
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                item.target = self
                item.representedObject = node?.entry.id
                if title.hasPrefix("Replace ") {
                    item.isEnabled = model.canReplaceFork && model.selectedIDs.count == 1 && node?.entry.isDirectory == false
                } else if title == "New folder..." {
                    item.isEnabled = model.canCreateFolders
                } else if title == "Rename..." || title == "Move to folder..." {
                    item.isEnabled = model.canEditFolders && model.selectedIDs.count == 1
                } else {
                    item.isEnabled = title == "Copy" ? !model.busy && !model.selectedIDs.isEmpty
                        : model.canInsertFiles && (title != "Rename..." && title != "Move to folder..." || model.selectedIDs.count == 1)
                }
                menu.addItem(item)
            }

            return menu
        }

        @objc private func copyItems(_ sender: NSMenuItem) { model.copySelection() }
        @objc private func replaceDataFork(_ sender: NSMenuItem) { model.replaceFork(.data) }
        @objc private func replaceResourceFork(_ sender: NSMenuItem) { model.replaceFork(.resource) }
        @objc private func pasteItems(_ sender: NSMenuItem) {
            let entry = (sender.representedObject as? UInt32).flatMap { nodes[$0]?.entry }
            model.pasteItems(into: entry.map { $0.isDirectory ? $0.id : $0.parentID } ?? 2)
        }
        @objc private func newFolder(_ sender: NSMenuItem) {
            let id = sender.representedObject as? UInt32
            let entry = id.flatMap { nodes[$0]?.entry }
            model.createFolder(parentID: entry.map { $0.isDirectory ? $0.id : $0.parentID } ?? 2)
        }
        @objc private func renameItem(_ sender: NSMenuItem) {
            if let id = sender.representedObject as? UInt32 { model.renameItem(id) }
        }
        @objc private func moveItem(_ sender: NSMenuItem) {
            if let id = sender.representedObject as? UInt32 { model.chooseMoveDestination(id) }
        }
        @objc private func deleteItem(_ sender: NSMenuItem) {
            model.deleteSelection()
        }
    }
}

final class ImageOutlineCell: NSTableCellView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        textField?.currentEditor() == nil ? nil : super.hitTest(point)
    }
}

final class ImageOutlineView: NSOutlineView {
    weak var actionCoordinator: ImageOutline.Coordinator?
    private var pendingRename: DispatchWorkItem?
    private var renameMonitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window { window.acceptsMouseMovedEvents = true }
        else { cancelPendingRename() }
    }

    private func cancelPendingRename() {
        pendingRename?.cancel()
        pendingRename = nil
        if let renameMonitor { NSEvent.removeMonitor(renameMonitor) }
        renameMonitor = nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        actionCoordinator?.menu(for: row(at: convert(event.locationInWindow, from: nil)))
    }

    override func mouseDown(with event: NSEvent) {
        cancelPendingRename()
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point)
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let nameHit = isNameText(at: point, row: row)
        if event.clickCount == 2, modifiers.isEmpty, nameHit {
            if !selectedRowIndexes.contains(row) {
                selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
            actionCoordinator?.beginEditingName(at: row)
            return
        }
        if event.modifierFlags.contains(.option), !event.modifierFlags.contains(.shift), row >= 0 {
            window?.makeFirstResponder(self)
            if selectedRowIndexes.contains(row) { deselectRow(row) }
            else { selectRowIndexes(IndexSet(integer: row), byExtendingSelection: true) }
        } else {
            super.mouseDown(with: event)
        }
        guard event.clickCount == 1, modifiers.isEmpty, nameHit else { return }
        let location = NSEvent.mouseLocation
        let clickLocation = window?.convertPoint(toScreen: event.locationInWindow)
        guard let clickLocation, hypot(location.x - clickLocation.x, location.y - clickLocation.y) < 3 else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.cancelPendingRename()
            guard self.window?.isKeyWindow == true, NSEvent.pressedMouseButtons == 0,
                  self.selectedRowIndexes == IndexSet(integer: row),
                  hypot(NSEvent.mouseLocation.x - location.x, NSEvent.mouseLocation.y - location.y) < 3 else { return }
            self.actionCoordinator?.beginEditingName(at: row)
        }
        pendingRename = work
        renameMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDown,
                                                                     .otherMouseDown, .scrollWheel, .keyDown]) { [weak self] event in
            self?.cancelPendingRename()
            return event
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    private func isNameText(at point: NSPoint, row: Int) -> Bool {
        guard row >= 0, let cell = view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTableCellView,
              let field = cell.textField else { return false }
        var rect = convert(field.bounds, from: field)
        rect.size.width = min(rect.width, field.cell?.cellSize.width ?? rect.width)
        return rect.contains(point)
    }

    @objc func copy(_ sender: Any?) { actionCoordinator?.model.copySelection() }
    @objc func paste(_ sender: Any?) { actionCoordinator?.model.pasteItems() }
    @objc func delete(_ sender: Any?) { actionCoordinator?.model.deleteSelection() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleCommandDelete(event, deleting: { delete(nil) }) { return true }
        return super.performKeyEquivalent(with: event)
    }

    func handleCommandDelete(_ event: NSEvent, deleting: () -> Void) -> Bool {
        if event.type == .keyDown, event.keyCode == 51,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           window?.firstResponder === self,
           let model = actionCoordinator?.model, model.canInsertFiles, !model.selectedIDs.isEmpty {
            deleting()
            return true
        }
        return false
    }
}
