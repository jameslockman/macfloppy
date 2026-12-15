import AppKit
import SwiftUI
import UniformTypeIdentifiers
import HFSCore
import FloppyIO

struct ReadOnlyOutline: NSViewRepresentable {
    @ObservedObject var model: Model
    let volume: any ReadOnlyDiskVolume

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = NSOutlineView()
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
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.documentView = outline
        context.coordinator.outline = outline
        return scroll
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
        private var displayedDocument: UUID?
        private var volume: (any ReadOnlyDiskVolume)?
        private var suppressSelection = false

        init(model: Model) { self.model = model }

        func update(volume: any ReadOnlyDiskVolume) {
            guard let outline else { return }
            if displayedDocument != model.documentID {
                let all = volume.entries.map(Node.init)
                nodes = Dictionary(uniqueKeysWithValues: all.map { ($0.entry.id, $0) })
                groups = Dictionary(grouping: all, by: { $0.entry.parentID })
                self.volume = volume
                displayedDocument = model.documentID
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
            (item as? Node)?.entry.isDirectory == true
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
                field.stringValue = node.entry.name
                let icon = NSImageView()
                icon.image = NSImage(systemSymbolName: node.entry.isDirectory ? "folder" : "doc",
                                     accessibilityDescription: nil)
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
                field.stringValue = node.entry.isDirectory ? "" : String(node.entry.size)
                field.alignment = .right
                field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 3).isActive = true
            }
            NSLayoutConstraint.activate([
                field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -3),
                field.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            return cell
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
            let writer = ReadOnlyPromiseWriter(volume: volume, entry: node.entry)
            let type = node.entry.isDirectory ? UTType.folder.identifier : UTType.data.identifier
            let promise = NSFilePromiseProvider(fileType: type, delegate: writer)
            promise.userInfo = writer
            return promise
        }
    }
}
