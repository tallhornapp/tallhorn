import AppKit
import SuiteDesign
import SwiftUI

/// Identifies a node by the ids of its ancestors and itself, from the root down.
/// Stable across reloads, so expansion and selection survive a new revision.
nonisolated public struct TreePath: Hashable, Sendable, CustomStringConvertible {
    public var components: [String]

    public init(_ components: [String] = []) {
        self.components = components
    }

    /// The invisible root; its children are the top-level rows.
    public static let root = TreePath()

    public var depth: Int { components.count }
    public var isRoot: Bool { components.isEmpty }

    public func appending(_ id: String) -> TreePath {
        TreePath(components + [id])
    }

    public var description: String { components.joined(separator: " › ") }
}

/// One row of an `OutlineTree`, precomputed by the app (off the main actor when it's expensive).
nonisolated public struct TreeNode: Hashable, Sendable {
    /// Longest value string the tree shows; longer values are cut with "…" (DOC-08).
    public static let maxDisplayLength = 256

    /// Unique among its siblings (a field name, or an array index); becomes the last `TreePath` component.
    public var id: String
    /// What the Key column shows (often the same as `id`).
    public var key: String
    /// Display value, at most `maxDisplayLength` characters.
    public var value: String
    public var kind: ValueKind
    /// Short type name for the Type column ("String", "Int64", "Array").
    public var typeName: String
    /// Whether the node has (or may have) children. They're only requested when the node expands.
    public var isExpandable: Bool

    public init(
        id: String, key: String? = nil, value: String, kind: ValueKind, typeName: String, isExpandable: Bool = false
    ) {
        self.id = id
        self.key = key ?? id
        self.value = Self.truncated(value)
        self.kind = kind
        self.typeName = typeName
        self.isExpandable = isExpandable
    }

    /// The spoken form of the row: "key: value, type".
    public var accessibilityLabel: String { "\(key): \(value), \(typeName)" }

    static func truncated(_ value: String) -> String {
        // utf8.count is O(1) for native strings, so short values skip the walk. The cut counts scalars: one
        // Character can hold megabytes of combining marks, which would stall text layout.
        guard value.utf8.count > maxDisplayLength else { return value }
        let scalars = value.unicodeScalars
        guard scalars.count > maxDisplayLength else { return value }
        return String(String.UnicodeScalarView(scalars.prefix(maxDisplayLength - 1))) + "…"
    }
}

/// Supplies an `OutlineTree`'s nodes on demand. The tree asks only for what is visible: the children of
/// expanded nodes, one chunk at a time, so a node with 50,000 children costs one chunk until the user asks
/// for more. Called on the main actor; keep each call cheap (the app decodes lazily from its own storage).
public protocol OutlineTreeSource: AnyObject {
    /// Changes whenever the content does. The tree reloads only when it changes (or the source is replaced).
    var revision: Int { get }
    /// Number of children of `path` (`TreePath.root` for the top level).
    func numberOfChildren(of path: TreePath) -> Int
    /// Children of `path` in `range` (a sub-range of `0..<numberOfChildren(of: path)`).
    func children(of path: TreePath, in range: Range<Int>) -> [TreeNode]
}

/// A lazy, native key / value / type tree (view-based NSOutlineView) for SwiftUI. See `appkit-data-views`.
public struct OutlineTree: NSViewControllerRepresentable {
    public var source: any OutlineTreeSource
    public var dataFontSize: DataFontSize
    /// Nodes this deep (1 = top-level rows) start expanded the first time they appear.
    public var initialExpansionDepth: Int
    public var chunkSize: Int
    public var accessibilityLabel: String
    @Binding public var selection: TreePath?
    public var onOpen: (TreePath) -> Void
    /// Text for ⌘C on the selected node; nil → the node's display value.
    public var copyText: ((TreePath) -> String?)?
    /// Items for the context menu of a node; empty → no menu.
    public var contextMenu: ((TreePath) -> [NSMenuItem])?
    /// A selection set from outside (not by the user in the tree) also expands that node, to show what's inside it
    /// (e.g. drilling into a nested value from another view).
    public var expandsSelection: Bool
    /// Raise it to give the tree keyboard focus (a menu command); the value it appears with isn't a request.
    public var focusRequest: Int

    public init(
        source: any OutlineTreeSource, dataFontSize: DataFontSize = .default, initialExpansionDepth: Int = 0,
        chunkSize: Int = OutlineTreeController.defaultChunkSize, accessibilityLabel: String? = nil,
        selection: Binding<TreePath?>, onOpen: @escaping (TreePath) -> Void = { _ in },
        copyText: ((TreePath) -> String?)? = nil, contextMenu: ((TreePath) -> [NSMenuItem])? = nil,
        expandsSelection: Bool = false, focusRequest: Int = 0
    ) {
        self.focusRequest = focusRequest
        self.source = source
        self.dataFontSize = dataFontSize
        self.initialExpansionDepth = initialExpansionDepth
        self.chunkSize = chunkSize
        self.accessibilityLabel =
            accessibilityLabel ?? String(localized: "suite.outlineTree.documentTree", defaultValue: "Document Tree")
        self._selection = selection
        self.onOpen = onOpen
        self.copyText = copyText
        self.contextMenu = contextMenu
        self.expandsSelection = expandsSelection
    }

    public func makeNSViewController(context: Context) -> OutlineTreeController {
        let controller = OutlineTreeController()
        controller.onSelectionChange = { [selection = $selection] path in
            if selection.wrappedValue != path { selection.wrappedValue = path }
        }
        return controller
    }

    public func updateNSViewController(_ controller: OutlineTreeController, context: Context) {
        controller.onOpen = onOpen
        controller.copyText = copyText
        controller.contextMenuItems = contextMenu
        controller.chunkSize = chunkSize
        controller.initialExpansionDepth = initialExpansionDepth
        controller.dataFontSize = dataFontSize
        controller.outlineView.setAccessibilityLabel(accessibilityLabel)
        controller.apply(source: source)
        controller.select(selection, expand: expandsSelection)
        controller.focusRequests.update(focusRequest, focus: controller.outlineView)
    }
}

/// An outline row: a node, the invisible root, or the "Show 500 More" row at the end of a partly loaded list.
final class OutlineTreeItem: NSObject {
    let path: TreePath
    let node: TreeNode?
    weak var parent: OutlineTreeItem?
    let isShowMore: Bool
    /// Loaded children, in order; nil until the node is first expanded.
    var children: [OutlineTreeItem]?
    var totalChildren = 0

    init(path: TreePath, node: TreeNode?, parent: OutlineTreeItem?, isShowMore: Bool = false) {
        self.path = path
        self.node = node
        self.parent = parent
        self.isShowMore = isShowMore
    }

    private(set) lazy var showMoreItem = OutlineTreeItem(path: path, node: nil, parent: self, isShowMore: true)

    var hasMore: Bool { (children?.count ?? 0) < totalChildren }
    var displayedChildCount: Int { (children?.count ?? 0) + (hasMore ? 1 : 0) }
}

/// The AppKit side of `OutlineTree`. Owns expansion, loaded chunks and first responder; the app owns the
/// nodes (through `OutlineTreeSource`) and the selection.
public final class OutlineTreeController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate,
    NSMenuItemValidation, NSMenuDelegate
{
    /// Children are loaded this many at a time (DOC-02).
    public static let defaultChunkSize = 500

    public let outlineView = OutlineTreeView()
    let focusRequests = FocusRequestHandler()
    public private(set) var source: (any OutlineTreeSource)?
    /// Number of full reloads (tests assert that an unchanged revision doesn't reload).
    public private(set) var reloadCount = 0
    /// Nodes built so far (tests assert laziness).
    public private(set) var materializedNodeCount = 0
    public var chunkSize = defaultChunkSize
    public var initialExpansionDepth = 0
    /// ⌥-click "expand all" stops after materializing this many nodes or reaching this depth below the item.
    public var expandAllNodeLimit = 2_000
    public var expandAllDepthLimit = 10
    public var onSelectionChange: (TreePath?) -> Void = { _ in }
    public var onOpen: (TreePath) -> Void = { _ in }
    public var copyText: ((TreePath) -> String?)?
    public var contextMenuItems: ((TreePath) -> [NSMenuItem])?
    public var pasteboard = NSPasteboard.general
    public var dataFontSize = DataFontSize.default {
        didSet {
            guard dataFontSize != oldValue else { return }
            outlineView.rowHeight = rowHeight
            outlineView.reloadData()
        }
    }

    private var appliedRevision: Int?
    private var root = OutlineTreeItem(path: .root, node: nil, parent: nil)
    private var itemsByPath: [TreePath: OutlineTreeItem] = [:]
    private var isSyncingSelection = false

    static let keyColumn = NSUserInterfaceItemIdentifier("OutlineTree.key")
    static let valueColumn = NSUserInterfaceItemIdentifier("OutlineTree.value")
    static let typeColumn = NSUserInterfaceItemIdentifier("OutlineTree.type")
    static let showMoreCell = NSUserInterfaceItemIdentifier("OutlineTree.showMore")

    public override func loadView() {
        outlineView.style = .fullWidth
        outlineView.usesAlternatingRowBackgroundColors = true
        outlineView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outlineView.allowsMultipleSelection = false
        outlineView.allowsColumnReordering = false
        outlineView.autoresizesOutlineColumn = false
        outlineView.indentationPerLevel = 14
        outlineView.rowHeight = rowHeight
        outlineView.intercellSpacing = NSSize(width: 6, height: 2)
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.target = self
        outlineView.doubleAction = #selector(openClickedRow)
        outlineView.controller = self
        outlineView.setAccessibilityLabel(
            String(localized: "suite.outlineTree.documentTree", defaultValue: "Document Tree"))
        let menu = NSMenu()
        menu.delegate = self
        outlineView.menu = menu

        let columns: [(NSUserInterfaceItemIdentifier, String, CGFloat, NSTableColumn.ResizingOptions)] = [
            (Self.keyColumn, String(localized: "suite.outlineTree.key", defaultValue: "Key"), 180, .userResizingMask),
            (
                Self.valueColumn, String(localized: "suite.outlineTree.value", defaultValue: "Value"), 240,
                [.autoresizingMask, .userResizingMask]
            ),
            (Self.typeColumn, String(localized: "suite.outlineTree.type", defaultValue: "Type"), 88, .userResizingMask),
        ]
        for (identifier, title, width, resizing) in columns {
            let column = NSTableColumn(identifier: identifier)
            column.title = title
            column.width = width
            column.minWidth = 48
            column.resizingMask = resizing
            outlineView.addTableColumn(column)
        }
        outlineView.outlineTableColumn = outlineView.tableColumns[0]

        let scrollView = NSScrollView()
        scrollView.documentView = outlineView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        view = scrollView
    }

    private var hasFittedColumns = false
    /// Set once the user resizes the Key column: from then on it keeps their width.
    private(set) var userSizedKeyColumn = false
    private var isFittingKeyColumn = false
    private var isReloading = false

    public override func viewDidLayout() {
        super.viewDidLayout()
        // Columns are added before the view has a width; fit them (only Value stretches) once it has one.
        guard !hasFittedColumns, view.bounds.width > 0 else { return }
        hasFittedColumns = true
        fitKeyColumn()
    }

    /// Narrowest and widest the Key column is fitted to.
    static let keyWidthRange: ClosedRange<CGFloat> = 120...360
    /// Rows looked at to fit the Key column: what's on screen and a little more, never a whole 50k-element array.
    static let keyFitRowLimit = 300

    /// Fits the Key column to the widest key in the first rows (indentation and disclosure triangle included), so
    /// documents' ids and long field names show whole (DOC-02); Value takes the rest. A width the user set stays.
    /// `growOnly` keeps it from narrowing while the same source reloads or the user expands a node, so it doesn't jump
    /// about; a new source fits afresh.
    func fitKeyColumn(growOnly: Bool = false, rows: Range<Int>? = nil) {
        guard !userSizedKeyColumn, let column = outlineView.tableColumn(withIdentifier: Self.keyColumn) else { return }
        let font = Typography.dataNSFont(dataFontSize)
        let columnStart = outlineView.rect(ofColumn: 0).minX
        let measured = rows ?? 0..<outlineView.numberOfRows
        var widest: CGFloat = 0
        for row in measured.clamped(to: 0..<outlineView.numberOfRows).prefix(Self.keyFitRowLimit) {
            guard let item = outlineView.item(atRow: row) as? OutlineTreeItem, let key = item.node?.key else {
                continue
            }
            let indent = outlineView.frameOfCell(atColumn: 0, row: row).minX - columnStart
            let text = ceil((key as NSString).size(withAttributes: [.font: font]).width)
            // The cell's insets (Spacing.xxs each side) and the label's own padding.
            widest = max(widest, indent + text + 2 * Spacing.xxs + 6)
        }
        var width = min(max(widest, Self.keyWidthRange.lowerBound), Self.keyWidthRange.upperBound)
        if growOnly { width = max(width, column.width) }
        isFittingKeyColumn = true
        defer { isFittingKeyColumn = false }
        if widest > 0, column.width != width { column.width = width }
        if view.bounds.width > 0 { outlineView.sizeToFit() }
    }

    /// A node's children can have longer keys, deeper in: the Key column grows to show them. Only that node's rows are
    /// measured (expand-all opens thousands), and a reload restoring expansion is fitted once it's done.
    public func outlineViewItemDidExpand(_ notification: Notification) {
        guard !isReloading, let item = notification.userInfo?["NSObject"] as? OutlineTreeItem else { return }
        let first = outlineView.row(forItem: item) + 1
        guard first > 0 else { return }
        fitKeyColumn(growOnly: true, rows: first..<(first + item.displayedChildCount))
    }

    public func outlineViewColumnDidResize(_ notification: Notification) {
        // Only Value stretches with the view, so a Key column resized outside `fitKeyColumn` is the user's doing.
        guard !isFittingKeyColumn,
            (notification.userInfo?["NSTableColumn"] as? NSTableColumn)?.identifier == Self.keyColumn
        else { return }
        userSizedKeyColumn = true
    }

    var rowHeight: CGFloat { ceil(Typography.dataNSFont(dataFontSize).boundingRectForFont.height) + 4 }

    // MARK: Applying data

    /// Shows `newSource`. Cheap and idempotent: nothing happens unless the source object or its revision
    /// changed. A reload keeps expansion, loaded chunks and selection for ids that still exist.
    public func apply(source newSource: any OutlineTreeSource) {
        loadViewIfNeeded()
        if let source, source === newSource, appliedRevision == newSource.revision { return }
        let isNewSource = source !== newSource
        source = newSource
        appliedRevision = newSource.revision
        reload()
        fitKeyColumn(growOnly: !isNewSource)
    }

    private func reload() {
        isReloading = true
        defer { isReloading = false }
        let isFirstLoad = reloadCount == 0
        reloadCount += 1
        let previouslyKnown = Set(itemsByPath.keys)
        // Expanded items, parents first, with how many children each had loaded.
        let expanded = itemsByPath.values
            .filter { outlineView.isItemExpanded($0) }
            .map { (path: $0.path, loaded: $0.children?.count ?? 0) }
            .sorted { $0.path.depth < $1.path.depth }
        let rootLoaded = root.children?.count ?? 0
        let selected = selectedPath

        root = OutlineTreeItem(path: .root, node: nil, parent: nil)
        itemsByPath = [:]
        loadChildren(of: root, upTo: rootLoaded)
        isSyncingSelection = true
        defer { isSyncingSelection = false }
        outlineView.reloadData()

        for entry in expanded {
            guard let item = itemsByPath[entry.path], item.node?.isExpandable == true else { continue }
            loadChildren(of: item, upTo: entry.loaded)
            outlineView.expandItem(item)
        }
        if initialExpansionDepth > 0 {
            autoExpand(root, known: isFirstLoad ? [] : previouslyKnown)
        }
        if let selected, let item = itemsByPath[selected] {
            let row = outlineView.row(forItem: item)
            if row >= 0 { outlineView.selectRowIndexes([row], byExtendingSelection: false) }
        }
        isSyncingSelection = false
        if selectedPath != selected { onSelectionChange(selectedPath) }
    }

    /// Expands nodes above `initialExpansionDepth` that weren't in the tree before.
    private func autoExpand(_ item: OutlineTreeItem, known: Set<TreePath>) {
        for child in item.children ?? [] where child.node?.isExpandable == true {
            guard child.path.depth <= initialExpansionDepth, !known.contains(child.path) else { continue }
            outlineView.expandItem(child)
            autoExpand(child, known: known)
        }
    }

    /// Loads chunks until at least `count` children (or all of them) are loaded. Always loads the first chunk.
    private func loadChildren(of item: OutlineTreeItem, upTo count: Int = 0) {
        if item.children == nil {
            item.children = []
            item.totalChildren = source?.numberOfChildren(of: item.path) ?? 0
            loadNextChunk(of: item)
        }
        while (item.children?.count ?? 0) < min(count, item.totalChildren) { loadNextChunk(of: item) }
    }

    @discardableResult
    private func loadNextChunk(of item: OutlineTreeItem) -> Int {
        guard let source, let loaded = item.children, loaded.count < item.totalChildren else { return 0 }
        let range = loaded.count..<min(item.totalChildren, loaded.count + max(chunkSize, 1))
        let nodes = source.children(of: item.path, in: range)
        let items = nodes.map { node in
            let child = OutlineTreeItem(path: item.path.appending(node.id), node: node, parent: item)
            itemsByPath[child.path] = child
            return child
        }
        materializedNodeCount += items.count
        item.children = loaded + items
        // A source that returns fewer nodes than promised must not leave a "Show More" row that loads nothing.
        if items.count < range.count { item.totalChildren = loaded.count + items.count }
        return items.count
    }

    /// Loads the next chunk under the "Show More" row's parent and replaces that row with the new rows.
    func showMore(for showMoreItem: OutlineTreeItem) {
        guard showMoreItem.isShowMore, let parent = showMoreItem.parent else { return }
        let wasSelected =
            outlineView.selectedRow >= 0 && outlineView.selectedRow == outlineView.row(forItem: showMoreItem)
        let before = parent.children?.count ?? 0
        let added = loadNextChunk(of: parent)
        let outlineParent: Any? = parent === root ? nil : parent
        outlineView.beginUpdates()
        outlineView.removeItems(at: [before], inParent: outlineParent, withAnimation: [])
        outlineView.insertItems(
            at: IndexSet(integersIn: before..<(before + added + (parent.hasMore ? 1 : 0))), inParent: outlineParent,
            withAnimation: [])
        outlineView.endUpdates()
        if wasSelected, added > 0, let first = parent.children?[before] {
            select(first.path)
        }
    }

    // MARK: Expand all (⌥-click)

    /// Expands `item` and its descendants breadth-first, loading only first chunks, and stops at
    /// `expandAllNodeLimit` materialized nodes or `expandAllDepthLimit` levels so a huge document can't hang.
    func expandAll(below item: OutlineTreeItem?) {
        let start = item ?? root
        let budgetEnd = materializedNodeCount + expandAllNodeLimit
        var queue: [(item: OutlineTreeItem, depth: Int)] = [(start, 0)]
        var index = 0
        while index < queue.count, materializedNodeCount < budgetEnd {
            let (current, depth) = queue[index]
            index += 1
            if current !== root {
                guard current.node?.isExpandable == true else { continue }
                outlineView.expandItem(current)
            }
            loadChildren(of: current)
            guard depth < expandAllDepthLimit else { continue }
            for child in current.children ?? [] where child.node?.isExpandable == true {
                queue.append((child, depth + 1))
            }
        }
    }

    // MARK: Selection

    public var selectedPath: TreePath? {
        let row = outlineView.selectedRow
        guard row >= 0, let item = outlineView.item(atRow: row) as? OutlineTreeItem, !item.isShowMore else {
            return nil
        }
        return item.path
    }

    /// Selects the node at `path`, expanding its ancestors if they're loaded (and, with `expand`, the node itself).
    /// Doesn't echo back to SwiftUI.
    public func select(_ path: TreePath?, expand: Bool = false) {
        guard path != selectedPath else { return }
        isSyncingSelection = true
        defer { isSyncingSelection = false }
        guard let path, let item = reveal(path) else {
            outlineView.deselectAll(nil)
            return
        }
        if expand, item.node?.isExpandable == true { outlineView.expandItem(item) }
        let row = outlineView.row(forItem: item)
        outlineView.selectRowIndexes([row], byExtendingSelection: false)
        outlineView.scrollRowToVisible(row)
    }

    /// Expands the ancestors of `path` (loading their first chunks) and returns its item, if loaded.
    private func reveal(_ path: TreePath) -> OutlineTreeItem? {
        var current = root
        for (depth, _) in path.components.enumerated() {
            if current !== root { outlineView.expandItem(current) }
            loadChildren(of: current)
            guard let next = itemsByPath[TreePath(Array(path.components[...depth]))] else { return nil }
            current = next
        }
        return current === root ? nil : current
    }

    public func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncingSelection else { return }
        onSelectionChange(selectedPath)
    }

    @objc func openClickedRow() {
        let row = outlineView.clickedRow >= 0 ? outlineView.clickedRow : outlineView.selectedRow
        activate(row: row)
    }

    /// Double-click or Return: opens a node, or loads more on a "Show More" row.
    func activate(row: Int) {
        guard row >= 0, let item = outlineView.item(atRow: row) as? OutlineTreeItem else { return }
        if item.isShowMore { showMore(for: item) } else { onOpen(item.path) }
    }

    @objc func showMoreClicked(_ sender: NSButton) {
        let row = outlineView.row(for: sender)
        guard row >= 0, let item = outlineView.item(atRow: row) as? OutlineTreeItem else { return }
        showMore(for: item)
    }

    // MARK: Data source

    public func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        let parent = item as? OutlineTreeItem ?? root
        guard parent.isShowMore == false, parent === root || parent.node?.isExpandable == true else { return 0 }
        loadChildren(of: parent)
        return parent.displayedChildCount
    }

    public func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        let parent = item as? OutlineTreeItem ?? root
        let children = parent.children ?? []
        return index < children.count ? children[index] : parent.showMoreItem
    }

    public func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? OutlineTreeItem)?.node?.isExpandable == true
    }

    // MARK: Delegate (cells)

    public func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let tableColumn, let item = item as? OutlineTreeItem else { return nil }
        if item.isShowMore { return showMoreView(for: item, column: tableColumn.identifier) }
        guard let node = item.node else { return nil }
        let cellView = textCell(identifier: tableColumn.identifier)
        let field = cellView.textField
        switch tableColumn.identifier {
        case Self.keyColumn:
            field?.stringValue = node.key
            field?.font = Typography.dataNSFont(dataFontSize)
            cellView.valueColor = .labelColor
            cellView.setAccessibilityLabel(node.accessibilityLabel)
        case Self.valueColumn:
            field?.stringValue = node.value
            field?.font = Typography.dataNSFont(dataFontSize)
            cellView.valueColor = ValueTypePalette.nsColor(for: node.kind)
            cellView.setAccessibilityLabel(node.value)
        default:
            field?.stringValue = node.typeName
            field?.font = .systemFont(ofSize: max(dataFontSize.points - 1, DataFontSize.range.lowerBound))
            cellView.valueColor = .secondaryLabelColor
            cellView.setAccessibilityLabel(node.typeName)
        }
        return cellView
    }

    public func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        let rowView = NSTableRowView()
        if let item = item as? OutlineTreeItem {
            rowView.setAccessibilityLabel(item.node?.accessibilityLabel ?? showMoreTitle(for: item))
        }
        return rowView
    }

    private func textCell(identifier: NSUserInterfaceItemIdentifier) -> ValueCellView {
        if let reused = outlineView.makeView(withIdentifier: identifier, owner: self) as? ValueCellView {
            return reused
        }
        let cellView = ValueCellView()
        cellView.identifier = identifier
        let field = NSTextField(labelWithString: "")
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.maximumNumberOfLines = 1
        field.allowsExpansionToolTips = true
        field.cell?.truncatesLastVisibleLine = true
        field.translatesAutoresizingMaskIntoConstraints = false
        cellView.addSubview(field)
        cellView.textField = field
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: cellView.leadingAnchor, constant: Spacing.xxs),
            field.trailingAnchor.constraint(equalTo: cellView.trailingAnchor, constant: -Spacing.xxs),
            field.centerYAnchor.constraint(equalTo: cellView.centerYAnchor),
        ])
        return cellView
    }

    func showMoreTitle(for item: OutlineTreeItem) -> String {
        guard let parent = item.parent else { return "" }
        let next = min(max(chunkSize, 1), parent.totalChildren - (parent.children?.count ?? 0))
        return String(localized: "suite.outlineTree.showMore", defaultValue: "Show \(next) More")
    }

    func showMoreDetail(for item: OutlineTreeItem) -> String {
        guard let parent = item.parent else { return "" }
        let shown = (parent.children?.count ?? 0).formatted()
        let total = parent.totalChildren.formatted()
        return String(localized: "suite.outlineTree.showingOf", defaultValue: "Showing \(shown) of \(total)")
    }

    private func showMoreView(for item: OutlineTreeItem, column: NSUserInterfaceItemIdentifier) -> NSView? {
        switch column {
        case Self.keyColumn:
            let cellView =
                outlineView.makeView(withIdentifier: Self.showMoreCell, owner: self) as? NSTableCellView
                ?? makeShowMoreCell()
            let button = cellView.subviews.compactMap { $0 as? NSButton }.first
            button?.title = showMoreTitle(for: item)
            button?.font = .systemFont(ofSize: max(dataFontSize.points - 1, DataFontSize.range.lowerBound))
            return cellView
        case Self.valueColumn:
            let cellView = textCell(identifier: column)
            cellView.textField?.stringValue = showMoreDetail(for: item)
            cellView.textField?.font = .systemFont(ofSize: max(dataFontSize.points - 1, DataFontSize.range.lowerBound))
            cellView.valueColor = .secondaryLabelColor
            cellView.setAccessibilityLabel(showMoreDetail(for: item))
            return cellView
        default:
            return nil
        }
    }

    private func makeShowMoreCell() -> NSTableCellView {
        let cellView = NSTableCellView()
        cellView.identifier = Self.showMoreCell
        // A borderless, link-colored button reads as an action in active and inactive windows alike.
        let button = NSButton(title: "", target: self, action: #selector(showMoreClicked(_:)))
        button.isBordered = false
        button.contentTintColor = .linkColor
        button.translatesAutoresizingMaskIntoConstraints = false
        cellView.addSubview(button)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: cellView.leadingAnchor, constant: Spacing.xxs),
            button.trailingAnchor.constraint(lessThanOrEqualTo: cellView.trailingAnchor, constant: -Spacing.xxs),
            button.centerYAnchor.constraint(equalTo: cellView.centerYAnchor),
        ])
        return cellView
    }

    // MARK: Copy (Edit ▸ Copy / ⌘C via the responder chain)

    @objc public func copy(_ sender: Any?) {
        guard let path = selectedPath, let item = itemsByPath[path], let node = item.node else { return }
        pasteboard.clearContents()
        pasteboard.setString(copyText?(path) ?? node.value, forType: .string)
    }

    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action == #selector(copy(_:)) ? selectedPath != nil : true
    }

    // MARK: Context menu

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.items = menuItems(forRow: outlineView.clickedRow)
    }

    func menuItems(forRow row: Int) -> [NSMenuItem] {
        guard row >= 0, let item = outlineView.item(atRow: row) as? OutlineTreeItem, !item.isShowMore,
            let contextMenuItems
        else { return [] }
        return contextMenuItems(item.path)
    }
}

/// NSOutlineView that routes ⌥-click "expand all" through the controller's bounded expansion and makes
/// Return activate the selected row.
public final class OutlineTreeView: NSOutlineView {
    weak var controller: OutlineTreeController?

    public override func expandItem(_ item: Any?, expandChildren: Bool) {
        guard expandChildren, let controller else {
            super.expandItem(item, expandChildren: expandChildren)
            return
        }
        controller.expandAll(below: item as? OutlineTreeItem)
    }

    public override func keyDown(with event: NSEvent) {
        // Return and Enter open the node (or load more on a "Show More" row), like Finder's list view.
        if event.keyCode == 36 || event.keyCode == 76, let controller {
            controller.activate(row: selectedRow)
        } else {
            super.keyDown(with: event)
        }
    }
}
