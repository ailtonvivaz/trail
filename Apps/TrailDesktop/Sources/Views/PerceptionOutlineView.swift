import AppKit
import SwiftUI

/// A narrow AppKit bridge for the navigation behavior SwiftUI's `OutlineGroup`
/// does not expose: controlled expansion, reveal, and horizontal scrolling.
/// Perception state and lifecycle remain owned by `PerceptionController`.
@MainActor
struct PerceptionOutlineView: NSViewRepresentable {
    let roots: [PerceptionTreeNode]
    let selectionStableID: String?
    let revealContext: String
    @Binding var selection: String?

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection)
    }

    func makeNSView(context: Context) -> PerceptionTreeScrollView {
        let scrollView = PerceptionTreeScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.horizontalScrollElasticity = .automatic

        let outlineView = NSOutlineView()
        let column = NSTableColumn(identifier: Coordinator.columnIdentifier)
        column.resizingMask = .userResizingMask
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column
        outlineView.headerView = nil
        outlineView.columnAutoresizingStyle = .noColumnAutoresizing
        outlineView.autoresizesOutlineColumn = false
        outlineView.indentationPerLevel = 16
        outlineView.intercellSpacing = NSSize(width: 0, height: 0)
        outlineView.rowSizeStyle = .medium
        outlineView.selectionHighlightStyle = .regular
        outlineView.allowsMultipleSelection = false
        outlineView.allowsEmptySelection = true
        outlineView.backgroundColor = .clear
        outlineView.delegate = context.coordinator
        outlineView.dataSource = context.coordinator
        scrollView.documentView = outlineView

        context.coordinator.attach(outlineView: outlineView, scrollView: scrollView)
        scrollView.layoutHandler = { [weak coordinator = context.coordinator, weak scrollView] in
            guard let scrollView else { return }
            coordinator?.updateColumnWidth(in: scrollView)
        }
        return scrollView
    }

    func updateNSView(_ scrollView: PerceptionTreeScrollView, context: Context) {
        context.coordinator.selection = $selection
        context.coordinator.update(
            roots: roots,
            selectedElementID: selection,
            selectedStableID: selectionStableID,
            revealContext: revealContext,
            in: scrollView
        )
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        static let columnIdentifier = NSUserInterfaceItemIdentifier("perception.element")
        private static let cellIdentifier = NSUserInterfaceItemIdentifier("perception.element.cell")

        var selection: Binding<String?>
        private weak var outlineView: NSOutlineView?
        private weak var scrollView: NSScrollView?
        private var roots: [Item] = []
        private var itemsByElementID: [String: Item] = [:]
        private var itemsByStableID: [String: Item] = [:]
        private var expandedStableIDs: Set<String> = []
        private var lastRoots: [PerceptionTreeNode] = []
        private var lastRevealSignature: RevealSignature?
        private var lastViewportSize: CGSize = .zero
        private var isSynchronizingSelection = false
        private var requiredContentWidth: CGFloat = 0

        init(selection: Binding<String?>) {
            self.selection = selection
        }

        func attach(outlineView: NSOutlineView, scrollView: NSScrollView) {
            self.outlineView = outlineView
            self.scrollView = scrollView
        }

        func update(
            roots nextRoots: [PerceptionTreeNode],
            selectedElementID: String?,
            selectedStableID: String?,
            revealContext: String,
            in scrollView: NSScrollView
        ) {
            guard let outlineView else { return }
            let signature = selectedStableID.map {
                RevealSignature(stableID: $0, context: revealContext)
            }
            let shouldReveal = signature != nil && signature != lastRevealSignature
            let hierarchyChanged = nextRoots != lastRoots

            if hierarchyChanged {
                let previousOrigin = scrollView.contentView.bounds.origin
                captureExpandedItems(in: outlineView)
                rebuild(from: nextRoots)
                isSynchronizingSelection = true
                outlineView.reloadData()
                restoreExpandedItems(in: outlineView)
                updateColumnWidth(in: scrollView)
                synchronizeSelection(
                    elementID: selectedElementID,
                    stableID: selectedStableID,
                    reveal: shouldReveal,
                    in: outlineView
                )
                isSynchronizingSelection = false
                if !shouldReveal {
                    restoreScrollOrigin(previousOrigin, in: scrollView)
                }
                lastRoots = nextRoots
            } else {
                updateColumnWidth(in: scrollView)
                synchronizeSelection(
                    elementID: selectedElementID,
                    stableID: selectedStableID,
                    reveal: shouldReveal,
                    in: outlineView
                )
            }

            lastRevealSignature = signature
        }

        func updateColumnWidth(in scrollView: NSScrollView) {
            guard let outlineView,
                  let column = outlineView.tableColumns.first
            else { return }
            let viewportSize = scrollView.contentSize
            let viewportChanged = abs(viewportSize.width - lastViewportSize.width) > 0.5
                || abs(viewportSize.height - lastViewportSize.height) > 0.5
            lastViewportSize = viewportSize

            let width = ceil(max(viewportSize.width, requiredContentWidth))
            if abs(column.width - width) > 0.5 {
                column.width = width
                var frame = outlineView.frame
                frame.size.width = width
                outlineView.frame = frame
            }

            if viewportChanged,
               outlineView.selectedRow >= 0,
               let selectedItem = outlineView.item(atRow: outlineView.selectedRow) as? Item {
                reveal(selectedItem, in: outlineView)
            }
        }

        func outlineView(
            _: NSOutlineView,
            numberOfChildrenOfItem item: Any?
        ) -> Int {
            (item as? Item)?.children.count ?? roots.count
        }

        func outlineView(
            _: NSOutlineView,
            child index: Int,
            ofItem item: Any?
        ) -> Any {
            (item as? Item)?.children[index] ?? roots[index]
        }

        func outlineView(_: NSOutlineView, isItemExpandable item: Any) -> Bool {
            !((item as? Item)?.children.isEmpty ?? true)
        }

        func outlineView(
            _ outlineView: NSOutlineView,
            viewFor _: NSTableColumn?,
            item: Any
        ) -> NSView? {
            guard let item = item as? Item else { return nil }
            let cell: PerceptionOutlineCellView
            if let reused = outlineView.makeView(
                withIdentifier: Self.cellIdentifier,
                owner: self
            ) as? PerceptionOutlineCellView {
                cell = reused
            } else {
                cell = PerceptionOutlineCellView()
                cell.identifier = Self.cellIdentifier
            }
            let row = outlineView.row(forItem: item)
            cell.configure(
                element: item.element,
                selected: row >= 0 && outlineView.selectedRowIndexes.contains(row)
            )
            return cell
        }

        func outlineView(_: NSOutlineView, heightOfRowByItem _: Any) -> CGFloat {
            40
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !isSynchronizingSelection,
                  let outlineView = notification.object as? NSOutlineView
            else { return }
            let nextSelection = (outlineView.item(atRow: outlineView.selectedRow) as? Item)?.element.id
            if selection.wrappedValue != nextSelection {
                selection.wrappedValue = nextSelection
            }
            updateVisibleCellSelection(in: outlineView)
        }

        private func rebuild(from nodes: [PerceptionTreeNode]) {
            itemsByElementID.removeAll(keepingCapacity: true)
            itemsByStableID.removeAll(keepingCapacity: true)

            func makeItem(_ node: PerceptionTreeNode, parent: Item?) -> Item {
                let item = Item(element: node.element, parent: parent)
                itemsByElementID[node.element.id] = item
                itemsByStableID[node.element.stableID] = item
                item.children = (node.children ?? []).map { makeItem($0, parent: item) }
                return item
            }

            roots = nodes.map { makeItem($0, parent: nil) }
            requiredContentWidth = Self.measureRequiredWidth(for: roots)
        }

        private func restoreExpandedItems(in outlineView: NSOutlineView) {
            func restore(_ items: [Item]) {
                for item in items where expandedStableIDs.contains(item.element.stableID) {
                    outlineView.expandItem(item)
                    restore(item.children)
                }
            }
            restore(roots)
        }

        private func captureExpandedItems(in outlineView: NSOutlineView) {
            var expanded: Set<String> = []
            func capture(_ items: [Item]) {
                for item in items {
                    if outlineView.isItemExpanded(item) {
                        expanded.insert(item.element.stableID)
                        capture(item.children)
                    }
                }
            }
            capture(roots)
            expandedStableIDs = expanded
        }

        private func synchronizeSelection(
            elementID: String?,
            stableID: String?,
            reveal: Bool,
            in outlineView: NSOutlineView
        ) {
            guard let item = elementID.flatMap({ itemsByElementID[$0] })
                ?? stableID.flatMap({ itemsByStableID[$0] })
            else {
                if outlineView.selectedRow >= 0 {
                    isSynchronizingSelection = true
                    outlineView.deselectAll(nil)
                    isSynchronizingSelection = false
                    updateVisibleCellSelection(in: outlineView)
                }
                return
            }

            if reveal {
                revealAncestors(of: item, in: outlineView)
            }
            let row = outlineView.row(forItem: item)
            guard row >= 0 else { return }
            if outlineView.selectedRow != row {
                isSynchronizingSelection = true
                outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                isSynchronizingSelection = false
                updateVisibleCellSelection(in: outlineView)
            }
            if reveal {
                self.reveal(item, in: outlineView)
            }
        }

        private func reveal(_ item: Item, in outlineView: NSOutlineView) {
            let row = outlineView.row(forItem: item)
            guard row >= 0 else { return }
            outlineView.scrollRowToVisible(row)

            guard let scrollView else { return }
            var depth = 0
            var parent = item.parent
            while parent != nil {
                depth += 1
                parent = parent?.parent
            }
            let maximumX = max(0, outlineView.frame.width - scrollView.contentSize.width)
            let targetX = max(0, CGFloat(depth) * outlineView.indentationPerLevel - 12)
            scrollView.contentView.scroll(to: NSPoint(
                x: min(targetX, maximumX),
                y: scrollView.contentView.bounds.origin.y
            ))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        private func revealAncestors(of item: Item, in outlineView: NSOutlineView) {
            var ancestors: [Item] = []
            var candidate = item.parent
            while let current = candidate {
                ancestors.append(current)
                candidate = current.parent
            }
            for ancestor in ancestors.reversed() {
                expandedStableIDs.insert(ancestor.element.stableID)
                outlineView.expandItem(ancestor)
            }
        }

        private func updateVisibleCellSelection(in outlineView: NSOutlineView) {
            let rows = outlineView.rows(in: outlineView.visibleRect)
            guard rows.location != NSNotFound else { return }
            for row in rows.location ..< NSMaxRange(rows) {
                let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false)
                    as? PerceptionOutlineCellView
                cell?.setSelected(outlineView.selectedRowIndexes.contains(row))
            }
        }

        private func restoreScrollOrigin(_ origin: NSPoint, in scrollView: NSScrollView) {
            guard let documentView = scrollView.documentView else { return }
            let maximumX = max(0, documentView.frame.width - scrollView.contentSize.width)
            let maximumY = max(0, documentView.frame.height - scrollView.contentSize.height)
            scrollView.contentView.scroll(to: NSPoint(
                x: min(max(0, origin.x), maximumX),
                y: min(max(0, origin.y), maximumY)
            ))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        private static func measureRequiredWidth(for roots: [Item]) -> CGFloat {
            let primaryFont = NSFont.systemFont(ofSize: NSFont.systemFontSize)
            let secondaryFont = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
            var required: CGFloat = 0

            func measure(_ items: [Item], depth: Int) {
                for item in items {
                    let primaryWidth = (item.element.displayName as NSString).size(
                        withAttributes: [.font: primaryFont]
                    ).width
                    let secondaryWidth = (item.secondaryText as NSString).size(
                        withAttributes: [.font: secondaryFont]
                    ).width
                    let hierarchyWidth = CGFloat(depth) * 16
                    let disclosureWidth: CGFloat = item.children.isEmpty ? 0 : 14
                    let cellChrome: CGFloat = 16 + disclosureWidth + 18 + 8 + 20
                    required = max(
                        required,
                        hierarchyWidth + cellChrome + max(primaryWidth, secondaryWidth)
                    )
                    measure(item.children, depth: depth + 1)
                }
            }

            measure(roots, depth: 0)
            return required
        }
    }
}

@MainActor
final class PerceptionTreeScrollView: NSScrollView {
    var layoutHandler: (() -> Void)?

    override func layout() {
        super.layout()
        layoutHandler?()
    }
}

@MainActor
private final class Item: NSObject {
    let element: DesktopPerceptionElement
    weak var parent: Item?
    var children: [Item] = []

    init(element: DesktopPerceptionElement, parent: Item?) {
        self.element = element
        self.parent = parent
    }

    var secondaryText: String {
        element.platformRole == element.role
            ? element.role
            : "\(element.role)  \(element.platformRole)"
    }
}

private struct RevealSignature: Hashable {
    let stableID: String
    let context: String
}

@MainActor
private final class PerceptionOutlineCellView: NSTableCellView {
    private let symbolView = NSImageView()
    private let primaryLabel = NSTextField(labelWithString: "")
    private let secondaryLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        symbolView.translatesAutoresizingMaskIntoConstraints = false
        symbolView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        symbolView.contentTintColor = .secondaryLabelColor
        primaryLabel.translatesAutoresizingMaskIntoConstraints = false
        primaryLabel.font = .systemFont(ofSize: NSFont.systemFontSize)
        primaryLabel.lineBreakMode = .byClipping
        primaryLabel.usesSingleLineMode = true
        secondaryLabel.translatesAutoresizingMaskIntoConstraints = false
        secondaryLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        secondaryLabel.lineBreakMode = .byClipping
        secondaryLabel.usesSingleLineMode = true

        addSubview(symbolView)
        addSubview(primaryLabel)
        addSubview(secondaryLabel)
        NSLayoutConstraint.activate([
            symbolView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            symbolView.centerYAnchor.constraint(equalTo: centerYAnchor),
            symbolView.widthAnchor.constraint(equalToConstant: 16),
            symbolView.heightAnchor.constraint(equalToConstant: 16),
            primaryLabel.leadingAnchor.constraint(equalTo: symbolView.trailingAnchor, constant: 8),
            primaryLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            primaryLabel.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            secondaryLabel.leadingAnchor.constraint(equalTo: primaryLabel.leadingAnchor),
            secondaryLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            secondaryLabel.topAnchor.constraint(equalTo: primaryLabel.bottomAnchor, constant: 1),
            secondaryLabel.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -3),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func configure(element: DesktopPerceptionElement, selected: Bool) {
        primaryLabel.stringValue = element.displayName
        secondaryLabel.stringValue = element.platformRole == element.role
            ? element.role
            : "\(element.role)  \(element.platformRole)"
        symbolView.image = NSImage(
            systemSymbolName: Self.roleSymbol(for: element.role),
            accessibilityDescription: nil
        )
        setAccessibilityLabel("\(element.displayName), \(secondaryLabel.stringValue)")
        setSelected(selected)
    }

    func setSelected(_ selected: Bool) {
        primaryLabel.textColor = selected ? .alternateSelectedControlTextColor : .labelColor
        secondaryLabel.textColor = selected
            ? .alternateSelectedControlTextColor.withAlphaComponent(0.78)
            : .secondaryLabelColor
        symbolView.contentTintColor = selected
            ? .alternateSelectedControlTextColor.withAlphaComponent(0.85)
            : .secondaryLabelColor
    }

    private static func roleSymbol(for role: String) -> String {
        switch role {
        case "button": "button.horizontal"
        case "textField", "searchField": "text.cursor"
        case "text": "textformat"
        case "image": "photo"
        case "list": "list.bullet"
        case "scrollView": "scroll"
        case "switch": "switch.2"
        default: "square.dashed"
        }
    }
}
