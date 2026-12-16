import AppKit
import SuiteDesign
import SwiftUI

/// A column in a `DataGrid`. Columns are built at runtime from the data (e.g. the union of document keys).
nonisolated public struct GridColumn: Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String
    /// The width a column starts at when it has no values to fit: with rows, a new column fits its title and the
    /// widest of its first values instead (`DataGridController.fittedWidth`).
    public var width: CGFloat
    /// Numeric columns are right-aligned with monospaced digits.
    public var isNumeric: Bool

    public init(id: String, title: String, width: CGFloat = 160, isNumeric: Bool = false) {
        self.id = id
        self.title = title
        self.width = width
        self.isNumeric = isNumeric
    }
}

/// A precomputed cell: display text (already truncated), its value kind (for color) and a spoken label.
nonisolated public struct GridCell: Hashable, Sendable {
    public var text: String
    public var kind: ValueKind
    public var accessibilityLabel: String
    /// The full text to edit in place; nil = not editable inline (e.g. objects and arrays).
    public var editText: String?
    /// The exact value as plain text, for copying when `text` is a shortened preview (a long string, a nested
    /// object's `{ 3 fields }`). nil → `text` is exact.
    public var copyText: String?

    public init(
        text: String, kind: ValueKind, accessibilityLabel: String? = nil, editText: String? = nil,
        copyText: String? = nil
    ) {
        self.text = text
        self.kind = kind
        self.accessibilityLabel = accessibilityLabel ?? text
        self.editText = editText
        self.copyText = copyText
    }

    /// Objects and arrays: shown as chips that drill in when the grid has `onDrillIn` (DOC-01).
    public var isContainer: Bool { kind == .object || kind == .array }
}

/// A context-menu command for the selected rows.
nonisolated public struct GridMenuItem: Sendable {
    public var title: String
    public var isDestructive: Bool
    public var action: @MainActor @Sendable (IndexSet) -> Void

    public init(title: String, isDestructive: Bool = false, action: @escaping @MainActor @Sendable (IndexSet) -> Void) {
        self.title = title
        self.isDestructive = isDestructive
        self.action = action
    }

    /// A separator between groups.
    public static let separator = GridMenuItem(title: "") { _ in }
}

/// Everything the grid shows. `revision` changes whenever the content does; the grid only reloads then.
nonisolated public struct GridData: Equatable, Sendable {
    public var revision: Int
    public var columns: [GridColumn]
    /// `rows[r][c]` matches `columns[c]`; nil means the field is absent in that row.
    public var rows: [[GridCell?]]
    /// A stable identity per row (e.g. a primary key), handed back with edits and cell references so the app acts
    /// on the row the user meant, never on whatever row sits at that index after a reload. Empty → none.
    public var rowIDs: [String?]
    /// Columns the data had beyond the ones shown (a cap on very wide data): the app says the table is partial.
    public var omittedColumnCount: Int

    public init(
        revision: Int, columns: [GridColumn], rows: [[GridCell?]], rowIDs: [String?] = [], omittedColumnCount: Int = 0
    ) {
        self.revision = revision
        self.columns = columns
        self.rows = rows
        self.rowIDs = rowIDs
        self.omittedColumnCount = omittedColumnCount
    }

    public static let empty = GridData(revision: 0, columns: [], rows: [])

    func rowID(_ row: Int) -> String? { rowIDs.indices.contains(row) ? rowIDs[row] : nil }
}

/// One cell, by row (index and identity) and column id.
nonisolated public struct GridCellRef: Hashable, Sendable {
    public var row: Int
    /// The row's identity from `GridData.rowIDs`, when the data has them.
    public var rowID: String?
    public var column: String

    public init(row: Int, rowID: String? = nil, column: String) {
        self.row = row
        self.rowID = rowID
        self.column = column
    }
}

/// An inline edit the user committed (EDT-04): the cell it began on and the new text.
nonisolated public struct GridCellEdit: Hashable, Sendable {
    public var cell: GridCellRef
    public var text: String

    public init(cell: GridCellRef, text: String) {
        self.cell = cell
        self.text = text
    }

    public var row: Int { cell.row }
    public var rowID: String? { cell.rowID }
    public var column: String { cell.column }
}

/// How the user arranged a grid's columns (DOC-01): order, widths, hidden and pinned. Ids the current data doesn't
/// have are kept, so a column that comes back on another page returns where the user put it.
nonisolated public struct GridColumnLayout: Codable, Equatable, Sendable {
    /// Unpinned column ids in the user's order.
    public var order: [String]
    public var widths: [String: Double]
    public var hidden: [String]
    /// Ids frozen on the leading side, in order.
    public var pinned: [String]

    public init(order: [String] = [], widths: [String: Double] = [:], hidden: [String] = [], pinned: [String] = []) {
        self.order = order
        self.widths = widths
        self.hidden = hidden
        self.pinned = pinned
    }

    // Each key is optional, so a layout saved by an older build still loads after a key is added.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        order = try container.decodeIfPresent([String].self, forKey: .order) ?? []
        widths = try container.decodeIfPresent([String: Double].self, forKey: .widths) ?? [:]
        hidden = try container.decodeIfPresent([String].self, forKey: .hidden) ?? []
        pinned = try container.decodeIfPresent([String].self, forKey: .pinned) ?? []
    }

    /// The columns to show, split into the pinned (leading) ones and the rest, in the user's order. Columns the
    /// layout doesn't know keep their place among the others.
    public func arrange(_ columns: [GridColumn]) -> (pinned: [GridColumn], main: [GridColumn]) {
        let visible = columns.filter { !hidden.contains($0.id) }
        let pinnedColumns = pinned.compactMap { id in visible.first { $0.id == id } }
        let rest = visible.filter { !pinned.contains($0.id) }
        let ordered = Self.refill(rest.map(\.id), known: order)
        let byID = Dictionary(rest.map { ($0.id, $0) }) { first, _ in first }
        return (pinnedColumns, ordered.compactMap { byID[$0] })
    }

    /// `ids` with the slots held by ids in `known` refilled in `known`'s order; the other ids stay where they are.
    static func refill(_ ids: [String], known: [String]) -> [String] {
        let rank = Dictionary(known.enumerated().map { ($1, $0) }) { first, _ in first }
        var queue = ids.filter { rank[$0] != nil }.sorted { rank[$0, default: 0] < rank[$1, default: 0] }[...]
        return ids.map { id in rank[id] == nil ? id : queue.popFirst() ?? id }
    }

    /// Records the unpinned columns' new order after a drag, keeping the positions of ids not shown.
    mutating func reorder(to shown: [String]) {
        let shownSet = Set(shown)
        var queue = shown[...]
        var result = order.map { shownSet.contains($0) ? (queue.popFirst() ?? $0) : $0 }
        result.append(contentsOf: queue)
        order = result
    }
}

/// A fast, native data grid (view-based NSTableView) for SwiftUI. See the `appkit-data-views` skill.
public struct DataGrid: NSViewControllerRepresentable {
    public var data: GridData
    public var dataFontSize: DataFontSize
    @Binding public var selection: IndexSet
    public var onOpen: (Int) -> Void
    /// Text to put on the pasteboard for ⌘C on the selected rows (e.g. JSON); nil → tab-separated exact cell text.
    public var copyText: ((IndexSet) -> String)?
    /// Called when an inline edit ends with a changed value. nil disables editing.
    public var onEditCell: ((GridCellEdit) -> Void)?
    /// Context-menu commands for the clicked/selected rows.
    public var menuItems: ((IndexSet) -> [GridMenuItem])?
    /// Context-menu commands for the clicked cell, shown above the row commands (DOC-06).
    public var cellMenuItems: ((GridCellRef) -> [GridMenuItem])?
    /// Text for ⌘C while a cell is focused (DOC-06); nil → the cell's exact text.
    public var copyCell: ((GridCellRef) -> String)?
    /// Clicking an object or array chip (DOC-01). nil shows them as plain text.
    public var onDrillIn: ((GridCellRef) -> Void)?
    /// Saves the user's column order, widths, hidden and pinned columns under this name (e.g. per collection).
    public var autosaveName: String?
    /// Set when `revision` only grows (a page counter): a late, older revision is then ignored instead of
    /// replacing newer rows. Leave off for content-hash revisions, which aren't ordered.
    public var ignoresOlderRevisions: Bool
    /// Raise it to give the grid keyboard focus (a menu command); the value it appears with isn't a request.
    public var focusRequest: Int

    public init(
        data: GridData, dataFontSize: DataFontSize = .default, selection: Binding<IndexSet>,
        onOpen: @escaping (Int) -> Void = { _ in }, copyText: ((IndexSet) -> String)? = nil,
        onEditCell: ((GridCellEdit) -> Void)? = nil, menuItems: ((IndexSet) -> [GridMenuItem])? = nil,
        cellMenuItems: ((GridCellRef) -> [GridMenuItem])? = nil, copyCell: ((GridCellRef) -> String)? = nil,
        onDrillIn: ((GridCellRef) -> Void)? = nil, autosaveName: String? = nil, ignoresOlderRevisions: Bool = false,
        focusRequest: Int = 0
    ) {
        self.focusRequest = focusRequest
        self.onEditCell = onEditCell
        self.menuItems = menuItems
        self.cellMenuItems = cellMenuItems
        self.copyCell = copyCell
        self.onDrillIn = onDrillIn
        self.autosaveName = autosaveName
        self.ignoresOlderRevisions = ignoresOlderRevisions
        self.data = data
        self.dataFontSize = dataFontSize
        self._selection = selection
        self.onOpen = onOpen
        self.copyText = copyText
    }

    public func makeNSViewController(context: Context) -> DataGridController {
        let controller = DataGridController()
        controller.onSelectionChange = { [selection = $selection] rows in
            if selection.wrappedValue != rows { selection.wrappedValue = rows }
        }
        return controller
    }

    public func updateNSViewController(_ controller: DataGridController, context: Context) {
        controller.onOpen = onOpen
        controller.onEditCell = onEditCell
        controller.menuItems = menuItems
        controller.cellMenuItems = cellMenuItems
        controller.copyText = copyText
        controller.copyCell = copyCell
        controller.onDrillIn = onDrillIn
        controller.ignoresOlderRevisions = ignoresOlderRevisions
        controller.dataFontSize = dataFontSize
        controller.autosaveName = autosaveName
        controller.apply(data)
        controller.select(selection)
        controller.focusRequests.update(focusRequest, focus: controller.tableView)
    }
}

/// The AppKit side of `DataGrid`. Owns scroll position, column layout, the focused cell and first responder; the
/// feature model owns the data and selection.
///
/// Pinned columns live in a second table on the leading side whose vertical scroll and selection follow the main
/// one (DOC-01).
public final class DataGridController: NSViewController, NSTableViewDataSource, NSTableViewDelegate,
    NSMenuItemValidation, NSTextFieldDelegate, NSMenuDelegate
{
    /// The scrolling table with every unpinned column.
    public let tableView = DataGridTableView()
    let focusRequests = FocusRequestHandler()
    /// The frozen table for pinned columns; empty (and zero width) while nothing is pinned.
    public let pinnedTableView = DataGridTableView()
    let scrollView = NSScrollView()
    let pinnedScrollView = NSScrollView()
    let pinnedDivider = GridDivider()
    private var pinnedWidth: NSLayoutConstraint?
    private var dividerWidth: NSLayoutConstraint?

    public private(set) var data = GridData.empty
    /// Number of full reloads performed (tests assert that unchanged data doesn't reload).
    public private(set) var reloadCount = 0
    private var hasApplied = false
    public var ignoresOlderRevisions = false
    public var onSelectionChange: (IndexSet) -> Void = { _ in }
    public var onOpen: (Int) -> Void = { _ in }
    public var onEditCell: ((GridCellEdit) -> Void)?
    public var menuItems: ((IndexSet) -> [GridMenuItem])?
    public var cellMenuItems: ((GridCellRef) -> [GridMenuItem])?
    public var copyCell: ((GridCellRef) -> String)?
    public var onDrillIn: ((GridCellRef) -> Void)? {
        didSet { if (onDrillIn == nil) != (oldValue == nil) { reloadTables() } }
    }
    /// The cell being edited inline (row, column index into `data.columns`).
    public private(set) var editingCell: (row: Int, column: Int)?
    /// The revision the inline edit began on: an edit is never committed against other rows.
    private var editingRevision: Int?
    /// The field being edited; end-of-editing notifications from any other field are ignored.
    private weak var editingField: NSTextField?
    /// Where that field sat when the edit began (table, table row and column): cell views are reused, so an edit is
    /// committed only while its field is still the cell it began in.
    private weak var editingTable: NSTableView?
    private var editingTableColumn: Int?
    /// The cell ⌘C copies (DOC-06): set by clicking a cell, moved with ← and →, cleared by Esc or a multi-row
    /// selection.
    public private(set) var focusedCell: GridCellRef?
    public var copyText: ((IndexSet) -> String)?
    public var pasteboard = NSPasteboard.general
    public var dataFontSize = DataFontSize.default {
        didSet {
            guard dataFontSize != oldValue else { return }
            for table in tables { table.rowHeight = rowHeight }
            reloadTables()
        }
    }

    /// The user's column arrangement, saved under `autosaveName`.
    public private(set) var layout = GridColumnLayout()
    /// Where layouts are saved (tests use their own suite).
    public var defaults = UserDefaults.standard
    public var autosaveName: String? {
        didSet {
            guard autosaveName != oldValue else { return }
            layout = autosaveName.flatMap(loadLayout) ?? GridColumnLayout()
            if hasApplied { syncColumns() }
        }
    }
    /// Set while columns are changed in code, so the table's resize and move notifications aren't saved as the
    /// user's choices.
    private var isSyncingColumns = false
    private var isSyncingSelection = false
    private var isSyncingScroll = false

    static let cellIdentifier = NSUserInterfaceItemIdentifier("DataGrid.cell")
    static let chipIdentifier = NSUserInterfaceItemIdentifier("DataGrid.chip")
    static let layoutKeyPrefix = "DataGrid.layout."

    var tables: [DataGridTableView] { [pinnedTableView, tableView] }
    private let rowMenu = NSMenu()
    private let headerMenu = NSMenu()

    public override func loadView() {
        for table in tables {
            table.style = .fullWidth
            table.gridStyleMask = [.solidVerticalGridLineMask]
            table.usesAlternatingRowBackgroundColors = true
            table.columnAutoresizingStyle = .noColumnAutoresizing
            table.allowsMultipleSelection = true
            table.allowsColumnReordering = true
            table.allowsColumnResizing = true
            table.allowsColumnSelection = false
            table.rowHeight = rowHeight
            table.intercellSpacing = NSSize(width: 6, height: 2)
            table.dataSource = self
            table.delegate = self
            table.target = self
            table.action = #selector(clickedCell(_:))
            table.doubleAction = #selector(openClickedRow(_:))
            table.controller = self
            table.menu = rowMenu
            table.headerView?.menu = headerMenu
        }
        tableView.setAccessibilityLabel(String(localized: "suite.dataGrid.results", defaultValue: "Results"))
        pinnedTableView.setAccessibilityLabel(
            String(localized: "suite.dataGrid.pinnedColumns", defaultValue: "Pinned Columns"))
        rowMenu.delegate = self
        headerMenu.delegate = self

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        pinnedScrollView.documentView = pinnedTableView
        pinnedScrollView.hasVerticalScroller = false
        pinnedScrollView.hasHorizontalScroller = false
        pinnedScrollView.isHidden = true

        // A hairline marks where the frozen columns end.
        pinnedDivider.isHidden = true
        let container = NSView()
        for subview in [pinnedScrollView, pinnedDivider, scrollView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(subview)
        }
        let pinnedWidth = pinnedScrollView.widthAnchor.constraint(equalToConstant: 0)
        let dividerWidth = pinnedDivider.widthAnchor.constraint(equalToConstant: 0)
        self.pinnedWidth = pinnedWidth
        self.dividerWidth = dividerWidth
        NSLayoutConstraint.activate([
            pinnedScrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            pinnedScrollView.topAnchor.constraint(equalTo: container.topAnchor),
            pinnedScrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            pinnedWidth,
            pinnedDivider.leadingAnchor.constraint(equalTo: pinnedScrollView.trailingAnchor),
            pinnedDivider.topAnchor.constraint(equalTo: container.topAnchor),
            pinnedDivider.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            dividerWidth,
            scrollView.leadingAnchor.constraint(equalTo: pinnedDivider.trailingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: container.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        view = container

        // Pinned rows scroll with the others.
        for clip in [scrollView.contentView, pinnedScrollView.contentView] {
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(clipViewBoundsChanged(_:)), name: NSView.boundsDidChangeNotification,
                object: clip)
        }
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        // A legacy horizontal scroller shortens the main table's visible rows: inset the pinned table to match.
        let scroller = scrollView.horizontalScroller
        let inset =
            scrollView.scrollerStyle == .legacy && scroller?.isHidden == false ? scroller?.frame.height ?? 0 : 0
        if pinnedScrollView.contentInsets.bottom != inset {
            pinnedScrollView.automaticallyAdjustsContentInsets = false
            pinnedScrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: inset, right: 0)
        }
    }

    var rowHeight: CGFloat { ceil(Typography.dataNSFont(dataFontSize).boundingRectForFont.height) + 4 }

    /// Applies new data. Cheap and idempotent: nothing happens unless `revision` changed.
    public func apply(_ newData: GridData) {
        loadViewIfNeeded()
        guard !hasApplied || newData.revision != data.revision else { return }
        if hasApplied, ignoresOlderRevisions, newData.revision < data.revision { return }
        // Reloading ends an inline edit, and the edit would then be committed against the new rows: abort it
        // first, so text typed for one row can never be written into whichever row now sits at that index.
        abortEditing()
        hasApplied = true
        data = newData
        focusedCell = nil
        syncColumns()
        reloadTables()
        reloadCount += 1
    }

    private func reloadTables() {
        // A table without columns (the pinned one, while nothing is pinned) has nothing to show, and tiling it gives it
        // a negative width, which AppKit reports as invalid view geometry on every reload.
        for table in tables where !table.tableColumns.isEmpty { table.reloadData() }
    }

    /// Selects rows in both tables. Reports the rows that exist (out-of-range ones are dropped) once.
    public func select(_ rows: IndexSet) {
        let valid = rows.filteredIndexSet { $0 < data.rows.count }
        // A table without columns isn't loaded (see `reloadTables`), so it has no rows to select.
        guard tables.contains(where: { !$0.tableColumns.isEmpty && $0.selectedRowIndexes != valid }) else { return }
        isSyncingSelection = true
        for table in tables { table.selectRowIndexes(valid, byExtendingSelection: false) }
        isSyncingSelection = false
        onSelectionChange(valid)
        updateFocusForSelection(valid)
    }

    // MARK: Columns (DOC-01)

    /// The columns on screen, leading to trailing (pinned first).
    public var visibleColumnIDs: [String] { tables.flatMap { $0.tableColumns.map(\.identifier.rawValue) } }

    private func syncColumns() {
        isSyncingColumns = true
        defer { isSyncingColumns = false }
        let (pinned, main) = layout.arrange(data.columns)
        sync(pinnedTableView, to: pinned)
        sync(tableView, to: main)
        updatePinnedWidth()
    }

    private func sync(_ table: NSTableView, to columns: [GridColumn]) {
        let wanted = Set(columns.map(\.id))
        for column in table.tableColumns where !wanted.contains(column.identifier.rawValue) {
            table.removeTableColumn(column)
        }
        for (index, spec) in columns.enumerated() {
            let identifier = NSUserInterfaceItemIdentifier(spec.id)
            let column: NSTableColumn
            if let existing = table.tableColumns.first(where: { $0.identifier == identifier }) {
                column = existing
                if let width = layout.widths[spec.id].map({ CGFloat($0) }) {
                    if column.width != width { column.width = width }
                } else {
                    // A width nobody chose was fitted to an earlier result: wider values widen it (never narrower,
                    // so columns don't jump while paging).
                    let fitted = fittedWidth(for: spec, header: column)
                    if fitted > column.width { column.width = fitted }
                }
            } else {
                column = NSTableColumn(identifier: identifier)
                column.minWidth = 40
                column.title = spec.title
                column.width = layout.widths[spec.id].map { CGFloat($0) } ?? fittedWidth(for: spec, header: column)
                table.addTableColumn(column)
            }
            column.title = spec.title
            column.headerCell.alignment = spec.isNumeric ? .right : .left
            column.headerToolTip = spec.title
            if let current = table.tableColumns.firstIndex(of: column), current != index {
                table.moveColumn(current, toColumn: index)
            }
        }
    }

    /// Widest a column starts: a long string shows its start, and the user can widen it.
    static let maxFittedWidth: CGFloat = 320
    /// Rows looked at to size a new column: the first page's worth, so a long page doesn't slow the first draw.
    static let fittedRowLimit = 200
    /// Values measured per column: the longest by length (the data font is monospaced, so length is a good guide).
    static let fittedCandidates = 6
    /// The cell's text field insets (2 pt each side) and the label's own padding, with a point to spare.
    static let cellPadding: CGFloat = 10
    /// A header's padding, including room for the sort indicator.
    static let headerPadding: CGFloat = 20
    /// A nested value's pill measured as it draws (text, chevron, bezel and padding): a guessed padding left chips a
    /// few points short of what they need.
    private let chipPrototype = GridChipButton.make(target: nil, action: nil)

    /// The width a new column starts at (DOC-01): wide enough for its title and the widest of its first values, so
    /// dates, ObjectIds, Int64s and decimals aren't cut off before the user has resized anything; at most
    /// `maxFittedWidth`. Without rows, the column's own width.
    func fittedWidth(for spec: GridColumn, header column: NSTableColumn) -> CGFloat {
        guard let index = data.columns.firstIndex(where: { $0.id == spec.id }), !data.rows.isEmpty else {
            return spec.width
        }
        // Each length counted once, then the longest few kept in one pass: sorting on lengths counted per comparison
        // took ~150 ms for a page of 500 new columns.
        var longest: [(length: Int, cell: GridCell)] = []
        for row in data.rows.prefix(Self.fittedRowLimit) where index < row.count {
            guard let cell = row[index] else { continue }
            let length = cell.text.utf16.count
            guard longest.count < Self.fittedCandidates || length > longest[longest.count - 1].length else { continue }
            let at = longest.firstIndex { $0.length < length } ?? longest.endIndex
            longest.insert((length, cell), at: at)
            if longest.count > Self.fittedCandidates { longest.removeLast() }
        }
        let font = cellFont(isNumeric: spec.isNumeric)
        let chips = onDrillIn != nil
        let content = longest.map { candidate in
            chips && candidate.cell.isContainer
                ? chipWidth(candidate.cell.text, font: Typography.dataNSFont(dataFontSize))
                : ceil((candidate.cell.text as NSString).size(withAttributes: [.font: font]).width) + Self.cellPadding
        }
        let headerFont = column.headerCell.font ?? .systemFont(ofSize: NSFont.systemFontSize)
        let title = ceil((spec.title as NSString).size(withAttributes: [.font: headerFont]).width) + Self.headerPadding
        return min(max(content.max() ?? 0, title, column.minWidth), Self.maxFittedWidth)
    }

    /// A chip's width in its cell: as wide as it draws `text`, plus the cell's 2 pt insets on each side.
    func chipWidth(_ text: String, font: NSFont) -> CGFloat {
        chipPrototype.attributedTitle = NSAttributedString(string: text, attributes: [.font: font])
        return ceil(chipPrototype.intrinsicContentSize.width) + 2 * GridChipButton.cellInset
    }

    private func cellFont(isNumeric: Bool) -> NSFont {
        isNumeric
            ? .monospacedDigitSystemFont(ofSize: dataFontSize.points, weight: .regular)
            : Typography.dataNSFont(dataFontSize)
    }

    private func updatePinnedWidth() {
        let columns = pinnedTableView.tableColumns
        pinnedWidth?.constant = columns.reduce(0) { $0 + $1.width + pinnedTableView.intercellSpacing.width }
        dividerWidth?.constant = columns.isEmpty ? 0 : 1
        pinnedScrollView.isHidden = columns.isEmpty
        pinnedDivider.isHidden = columns.isEmpty
    }

    public func tableViewColumnDidResize(_ notification: Notification) {
        guard !isSyncingColumns, let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn else { return }
        layout.widths[column.identifier.rawValue] = Double(column.width)
        if (notification.object as? NSTableView) === pinnedTableView { updatePinnedWidth() }
        saveLayout()
    }

    public func tableViewColumnDidMove(_ notification: Notification) {
        guard !isSyncingColumns, let table = notification.object as? NSTableView else { return }
        let ids = table.tableColumns.map(\.identifier.rawValue)
        if table === pinnedTableView {
            layout.pinned = ids + layout.pinned.filter { !ids.contains($0) }
        } else {
            layout.reorder(to: ids)
        }
        saveLayout()
    }

    /// Hides a column (header menu). The last visible column can't be hidden.
    public func hideColumn(_ id: String) {
        guard visibleColumnIDs.contains(id), visibleColumnIDs.count > 1 else { return }
        layout.hidden.append(id)
        if focusedCell?.column == id { setFocusedCell(nil) }
        changeLayout()
    }

    /// Shows every hidden column again.
    public func showAllColumns() {
        guard !layout.hidden.isEmpty else { return }
        layout.hidden = []
        changeLayout()
    }

    /// Freezes a column on the leading side, or lets it scroll again.
    public func setPinned(_ pinned: Bool, column id: String) {
        guard layout.pinned.contains(id) != pinned else { return }
        if pinned {
            layout.pinned.append(id)
        } else {
            // Back where the user put it among the scrolling columns (or its natural place).
            layout.pinned.removeAll { $0 == id }
        }
        changeLayout()
    }

    /// Pinning, hiding or showing a column keeps the selected rows selected (moving columns between the tables
    /// cleared it), and says nothing about it: the selection hasn't changed.
    private func changeLayout() {
        let selected = tableView.selectedRowIndexes
        isSyncingSelection = true
        syncColumns()
        reloadTables()
        for table in tables where !table.tableColumns.isEmpty && table.selectedRowIndexes != selected {
            table.selectRowIndexes(selected, byExtendingSelection: false)
        }
        isSyncingSelection = false
        saveLayout()
    }

    private func loadLayout(_ name: String) -> GridColumnLayout? {
        guard let stored = defaults.data(forKey: Self.layoutKeyPrefix + name) else { return nil }
        return try? JSONDecoder().decode(GridColumnLayout.self, from: stored)
    }

    private func saveLayout() {
        guard let autosaveName, let encoded = try? JSONEncoder().encode(layout) else { return }
        defaults.set(encoded, forKey: Self.layoutKeyPrefix + autosaveName)
    }

    // MARK: Data source & delegate

    public func numberOfRows(in tableView: NSTableView) -> Int { data.rows.count }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn,
            let columnIndex = data.columns.firstIndex(where: { $0.id == tableColumn.identifier.rawValue }),
            row < data.rows.count
        else { return nil }
        let spec = data.columns[columnIndex]
        let cell = columnIndex < data.rows[row].count ? data.rows[row][columnIndex] : nil
        let label =
            cell.map { "\(spec.title): \($0.accessibilityLabel)" } ?? "\(spec.title): "
            + String(localized: "suite.dataGrid.missing", defaultValue: "missing")
        let isFocused = focusedCell.map { $0.row == row && $0.column == spec.id } ?? false
        if let cell, cell.isContainer, onDrillIn != nil {
            let chipView =
                tableView.makeView(withIdentifier: Self.chipIdentifier, owner: self) as? GridCellView
                ?? makeChipView()
            chipView.setChip(
                cell.text, font: Typography.dataNSFont(dataFontSize), color: ValueTypePalette.nsColor(for: cell.kind))
            chipView.chip?.setAccessibilityLabel(label)
            chipView.setAccessibilityLabel(label)
            chipView.isFocusedCell = isFocused
            return chipView
        }
        let cellView =
            tableView.makeView(withIdentifier: Self.cellIdentifier, owner: self) as? GridCellView ?? makeCellView()
        let field = cellView.textField
        // A reused view must never arrive editable: only `beginEditing` starts an edit, on the cell it names.
        if let field, field !== editingField {
            field.isEditable = false
            field.delegate = nil
        }
        field?.stringValue = cell?.text ?? ""
        field?.font = cellFont(isNumeric: spec.isNumeric)
        field?.alignment = spec.isNumeric ? .right : .left
        cellView.valueColor = cell.map { ValueTypePalette.nsColor(for: $0.kind) } ?? .tertiaryLabelColor
        cellView.setAccessibilityLabel(label)
        cellView.isFocusedCell = isFocused
        return cellView
    }

    private func makeCellView() -> GridCellView {
        let cellView = GridCellView()
        cellView.identifier = Self.cellIdentifier
        let field = NSTextField(labelWithString: "")
        field.lineBreakMode = .byTruncatingTail
        // One line per cell whatever the text holds (CR, U+2028…): rows have a fixed height.
        field.usesSingleLineMode = true
        field.maximumNumberOfLines = 1
        field.allowsExpansionToolTips = true
        field.cell?.truncatesLastVisibleLine = true
        field.translatesAutoresizingMaskIntoConstraints = false
        cellView.addSubview(field)
        cellView.textField = field
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: cellView.leadingAnchor, constant: 2),
            field.trailingAnchor.constraint(equalTo: cellView.trailingAnchor, constant: -2),
            field.centerYAnchor.constraint(equalTo: cellView.centerYAnchor),
        ])
        return cellView
    }

    /// An object or array as a small pill button that drills in (DOC-01).
    private func makeChipView() -> GridCellView {
        let cellView = GridCellView()
        cellView.identifier = Self.chipIdentifier
        let chip = GridChipButton.make(target: self, action: #selector(chipClicked(_:)))
        chip.toolTip = String(localized: "suite.dataGrid.showContents", defaultValue: "Show Contents")
        chip.translatesAutoresizingMaskIntoConstraints = false
        chip.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        cellView.addSubview(chip)
        cellView.chip = chip
        NSLayoutConstraint.activate([
            chip.leadingAnchor.constraint(equalTo: cellView.leadingAnchor, constant: GridChipButton.cellInset),
            chip.trailingAnchor.constraint(
                lessThanOrEqualTo: cellView.trailingAnchor, constant: -GridChipButton.cellInset),
            chip.centerYAnchor.constraint(equalTo: cellView.centerYAnchor),
        ])
        return cellView
    }

    @objc func chipClicked(_ sender: NSButton) {
        guard let table = tables.first(where: { sender.isDescendant(of: $0) }) else { return }
        let row = table.row(for: sender)
        let column = table.column(for: sender)
        guard row >= 0, column >= 0, row < data.rows.count else { return }
        onDrillIn?(cellRef(row: row, column: table.tableColumns[column].identifier.rawValue))
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncingSelection, let source = notification.object as? NSTableView else { return }
        let rows = source.selectedRowIndexes
        isSyncingSelection = true
        for table in tables where table !== source && table.selectedRowIndexes != rows {
            table.selectRowIndexes(rows, byExtendingSelection: false)
        }
        isSyncingSelection = false
        onSelectionChange(rows)
        updateFocusForSelection(rows)
    }

    @objc func clipViewBoundsChanged(_ notification: Notification) {
        guard !isSyncingScroll, let source = notification.object as? NSClipView else { return }
        let target = source === scrollView.contentView ? pinnedScrollView.contentView : scrollView.contentView
        guard target.bounds.origin.y != source.bounds.origin.y else { return }
        isSyncingScroll = true
        defer { isSyncingScroll = false }
        target.scroll(to: NSPoint(x: target.bounds.origin.x, y: source.bounds.origin.y))
        (target.superview as? NSScrollView)?.reflectScrolledClipView(target)
    }

    // MARK: Opening and editing (EDT-04)

    @objc func openClickedRow(_ sender: Any?) {
        let table = sender as? NSTableView ?? tableView
        doubleClicked(row: table.clickedRow, column: table.clickedColumn, in: table)
    }

    /// Double-click: edit a scalar cell in place (EDT-04), otherwise open the row. Clicks outside the rows (the
    /// header, the empty space below them) do nothing.
    func doubleClicked(row: Int, column: Int, in table: NSTableView) {
        guard row >= 0, row < data.rows.count else { return }
        if column >= 0, beginEditing(row: row, column: column, in: table) { return }
        onOpen(row)
    }

    /// Return opens the selected row, like a double-click.
    func openSelectedRow() -> Bool {
        let rows = tableView.selectedRowIndexes
        guard rows.count == 1, let row = rows.first, row < data.rows.count else { return false }
        onOpen(row)
        return true
    }

    /// Starts an inline edit of a cell of the main table. Returns false when the cell isn't editable.
    @discardableResult
    public func beginEditing(row: Int, column: Int) -> Bool {
        beginEditing(row: row, column: column, in: tableView)
    }

    /// Starts an inline edit when the cell has edit text and editing is enabled. Returns false otherwise.
    @discardableResult
    func beginEditing(row: Int, column: Int, in table: NSTableView) -> Bool {
        guard onEditCell != nil, row < data.rows.count, column < table.tableColumns.count,
            let columnIndex = data.columns.firstIndex(where: {
                $0.id == table.tableColumns[column].identifier.rawValue
            }),
            columnIndex < data.rows[row].count, let cell = data.rows[row][columnIndex], let editText = cell.editText,
            let cellView = table.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTableCellView,
            let field = cellView.textField
        else { return false }
        editingCell = (row, columnIndex)
        editingRevision = data.revision
        editingField = field
        editingTable = table
        editingTableColumn = column
        field.stringValue = editText
        field.isEditable = true
        field.delegate = self
        view.window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        return true
    }

    public func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field === editingField,
            let (row, columnIndex) = editingCell
        else { return }
        let revision = editingRevision
        // The field must still be the cell the edit began in (its view may have been reused for another row).
        let inPlace = editingTable.map { $0.row(for: field) == row && $0.column(for: field) == editingTableColumn }
        editingCell = nil
        editingRevision = nil
        editingField = nil
        editingTable = nil
        editingTableColumn = nil
        field.isEditable = false
        field.delegate = nil
        let movement = (notification.userInfo?["NSTextMovement"] as? Int).flatMap(NSTextMovement.init(rawValue:))
        let cell = row < data.rows.count && columnIndex < data.rows[row].count ? data.rows[row][columnIndex] : nil
        let newText = field.stringValue
        field.stringValue = cell?.text ?? ""
        // Rows replaced while editing (a reload the abort didn't catch): the edit belonged to other rows.
        guard inPlace == true, revision == data.revision, movement != .cancel, let cell, newText != cell.editText
        else { return }
        onEditCell?(GridCellEdit(cell: cellRef(row: row, column: data.columns[columnIndex].id), text: newText))
    }

    /// Esc in an inline edit. A view-based table ends the edit itself without telling the delegate (no
    /// end-of-editing notification), which left the field editable and this controller still pointing at the cell:
    /// the reused field could then commit another row's text into this one. The edit is ended here instead.
    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)), control === editingField else { return false }
        abortEditing()
        return true
    }

    /// Ends an inline edit without committing it.
    private func abortEditing() {
        guard let field = editingField else { return }
        let hadFocus = field.currentEditor() != nil
        let display = editingCell.flatMap { cell -> String? in
            cell.row < data.rows.count && cell.column < data.rows[cell.row].count
                ? data.rows[cell.row][cell.column]?.text : nil
        }
        editingCell = nil
        editingRevision = nil
        editingField = nil
        editingTable = nil
        editingTableColumn = nil
        field.abortEditing()
        field.isEditable = false
        field.delegate = nil
        // Back to the display text (the edit text has no quotes).
        if let display { field.stringValue = display }
        if hadFocus { view.window?.makeFirstResponder(tableView) }
    }

    private func cellRef(row: Int, column: String) -> GridCellRef {
        GridCellRef(row: row, rowID: data.rowID(row), column: column)
    }

    // MARK: Focused cell (DOC-06)

    @objc func clickedCell(_ sender: Any?) {
        guard let table = sender as? NSTableView else { return }
        clicked(row: table.clickedRow, column: table.clickedColumn, in: table)
    }

    /// A single click focuses the clicked cell when it selected just that row; clicks on the header or below the
    /// rows leave the focus alone.
    func clicked(row: Int, column: Int, in table: NSTableView) {
        guard row >= 0, row < data.rows.count else { return }
        guard column >= 0, column < table.tableColumns.count, table.selectedRowIndexes == [row] else {
            return setFocusedCell(nil)
        }
        setFocusedCell(cellRef(row: row, column: table.tableColumns[column].identifier.rawValue))
    }

    /// Moves the focused cell one column left (-1) or right (+1); the first move focuses an edge cell. Returns
    /// false when there's no single selected row.
    @discardableResult
    func moveFocus(by delta: Int) -> Bool {
        let rows = tableView.selectedRowIndexes
        let columns = visibleColumnIDs
        guard rows.count == 1, let row = rows.first, row < data.rows.count, !columns.isEmpty else { return false }
        let next: Int
        if let current = focusedCell.flatMap({ cell in columns.firstIndex(of: cell.column) }) {
            next = min(max(current + delta, 0), columns.count - 1)
        } else {
            next = delta > 0 ? 0 : columns.count - 1
        }
        setFocusedCell(cellRef(row: row, column: columns[next]))
        if let index = tableView.tableColumns.firstIndex(where: { $0.identifier.rawValue == columns[next] }) {
            tableView.scrollColumnToVisible(index)
        }
        return true
    }

    /// Esc: back to copying whole rows.
    func clearFocus() -> Bool {
        guard focusedCell != nil else { return false }
        setFocusedCell(nil)
        return true
    }

    private func setFocusedCell(_ cell: GridCellRef?) {
        guard cell != focusedCell else { return }
        let old = focusedCell
        focusedCell = cell
        for ref in [old, cell].compactMap({ $0 }) { refreshCell(ref) }
    }

    /// Keeps the focused column when the selection moves to another single row (↑ ↓); drops it otherwise.
    private func updateFocusForSelection(_ rows: IndexSet) {
        guard let focused = focusedCell else { return }
        guard rows.count == 1, let row = rows.first, row < data.rows.count else { return setFocusedCell(nil) }
        if row != focused.row { setFocusedCell(cellRef(row: row, column: focused.column)) }
    }

    private func refreshCell(_ ref: GridCellRef) {
        guard ref.row < data.rows.count else { return }
        for table in tables {
            guard let column = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == ref.column }) else {
                continue
            }
            table.reloadData(forRowIndexes: [ref.row], columnIndexes: [column])
        }
    }

    // MARK: Context menus

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu === headerMenu {
            let column = headerMenuColumn { table in
                guard let header = table.headerView, let window = header.window else { return nil }
                return header.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            }
            guard let column else { return }
            menu.items = headerMenuItems(forColumn: column)
            return
        }
        let table = tables.first { $0.clickedRow >= 0 } ?? tableView
        menu.items = rowMenuItems(rightClicked: table.clickedRow, column: table.clickedColumn, in: table)
    }

    /// The column whose header was right-clicked. AppKit sets `clickedColumn` for header menus; where it doesn't,
    /// the mouse position in each header (from `mouse`) decides.
    func headerMenuColumn(mouse: (NSTableView) -> NSPoint?) -> String? {
        if let table = tables.first(where: { $0.clickedColumn >= 0 }) {
            return table.tableColumns[table.clickedColumn].identifier.rawValue
        }
        for table in tables {
            guard let header = table.headerView, let point = mouse(table), header.bounds.contains(point) else {
                continue
            }
            let column = header.column(at: point)
            if column >= 0 { return table.tableColumns[column].identifier.rawValue }
        }
        return nil
    }

    /// A right-click at `row` and `column` of `table`: a row outside the selection becomes the selection, as in
    /// Finder.
    func rowMenuItems(rightClicked row: Int, column: Int, in table: NSTableView) -> [NSMenuItem] {
        var rows = table.selectedRowIndexes
        if row >= 0, !rows.contains(row) {
            rows = [row]
            table.selectRowIndexes(rows, byExtendingSelection: false)
        }
        let clicked =
            row >= 0 && column >= 0 && column < table.tableColumns.count
            ? cellRef(row: row, column: table.tableColumns[column].identifier.rawValue) : nil
        return rowMenuItems(rows: rows, clickedCell: clicked)
    }

    /// The row menu: the clicked cell's commands (when one row is targeted), then the rows'. A right-clicked cell
    /// becomes the focused cell, so ⌘C copies what the menu acted on.
    func rowMenuItems(rows: IndexSet, clickedCell: GridCellRef?) -> [NSMenuItem] {
        guard !rows.isEmpty else { return [] }
        var items: [GridMenuItem] = []
        if let cellMenuItems, rows.count == 1, let cell = clickedCell, rows.contains(cell.row) {
            setFocusedCell(cell)
            items += cellMenuItems(cell) + [.separator]
        }
        items += menuItems?(rows) ?? []
        var built: [NSMenuItem] = items.map { item in
            guard !item.title.isEmpty else { return .separator() }
            let menuItem = NSMenuItem(title: item.title, action: #selector(performMenuItem(_:)), keyEquivalent: "")
            menuItem.target = self
            menuItem.representedObject = GridMenuBox(item: item, rows: rows)
            return menuItem
        }
        // A separator with nothing after it (no row commands) isn't shown.
        while built.last?.isSeparatorItem == true { built.removeLast() }
        return built
    }

    @objc func performMenuItem(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? GridMenuBox else { return }
        box.item.action(box.rows)
    }

    /// The header menu for one column: pin or unpin, hide, and show every hidden column.
    func headerMenuItems(forColumn id: String) -> [NSMenuItem] {
        let isPinned = layout.pinned.contains(id)
        let pin = NSMenuItem(
            title: isPinned
                ? String(localized: "suite.dataGrid.unpinColumn", defaultValue: "Unpin Column")
                : String(localized: "suite.dataGrid.pinColumn", defaultValue: "Pin Column"),
            action: #selector(togglePinned(_:)), keyEquivalent: "")
        let hide = NSMenuItem(
            title: String(localized: "suite.dataGrid.hideColumn", defaultValue: "Hide Column"),
            action: visibleColumnIDs.count > 1 ? #selector(hideColumnFromMenu(_:)) : nil, keyEquivalent: "")
        let showAll = NSMenuItem(
            title: String(localized: "suite.dataGrid.showAllColumns", defaultValue: "Show All Columns"),
            action: layout.hidden.isEmpty ? nil : #selector(showAllColumnsFromMenu(_:)), keyEquivalent: "")
        for item in [pin, hide, showAll] {
            item.target = self
            item.representedObject = id
        }
        return [pin, hide, .separator(), showAll]
    }

    @objc func togglePinned(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        setPinned(!layout.pinned.contains(id), column: id)
    }

    @objc func hideColumnFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        hideColumn(id)
    }

    @objc func showAllColumnsFromMenu(_ sender: NSMenuItem) { showAllColumns() }

    // MARK: Copy (Edit ▸ Copy / ⌘C via the responder chain; DOC-06)

    @objc public func copy(_ sender: Any?) {
        let rows = tableView.selectedRowIndexes
        guard !rows.isEmpty else { return }
        let text: String
        if let cell = focusedCell, rows == [cell.row] {
            text = copyCell?(cell) ?? field(row: cell.row, column: cell.column)
        } else {
            text =
                copyText?(rows)
                ?? rows.map { row in
                    visibleColumnIDs.map { field(row: row, column: $0) }.joined(separator: "\t")
                }.joined(separator: "\n")
        }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// A cell's exact text (never the shortened preview) as one tab-separated field; empty when the row lacks it.
    func field(row: Int, column: String) -> String {
        guard row < data.rows.count, let index = data.columns.firstIndex(where: { $0.id == column }),
            index < data.rows[row].count, let cell = data.rows[row][index]
        else { return "" }
        // A negative number isn't a formula; any text could be.
        return Self.tsvField(cell.copyText ?? cell.text, defusingFormulas: cell.kind != .number)
    }

    /// Tabs and line breaks become spaces, and text that starts like a spreadsheet formula (`=`, `+`, `-`, `@`,
    /// tab, CR) gets a leading `'` so pasting it into a spreadsheet can't run anything (DOC-06).
    nonisolated static func tsvField(_ text: String, defusingFormulas: Bool = true) -> String {
        var field = text
        if defusingFormulas, let first = text.unicodeScalars.first, "=+-@\t\r".unicodeScalars.contains(first) {
            field = "'" + text
        }
        return field.map { $0 == "\t" || $0.isNewline ? " " : String($0) }.joined()
    }

    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action == #selector(copy(_:)) ? !tableView.selectedRowIndexes.isEmpty : true
    }
}

/// Carries a menu command and its rows through `NSMenuItem.representedObject`.
private final class GridMenuBox: NSObject {
    let item: GridMenuItem
    let rows: IndexSet
    init(item: GridMenuItem, rows: IndexSet) {
        self.item = item
        self.rows = rows
    }
}

/// The grid's NSTableView: Return opens the selected row, ← and → move the focused cell, Esc clears it.
public final class DataGridTableView: NSTableView {
    weak var controller: DataGridController?

    public override func keyDown(with event: NSEvent) {
        guard let controller, event.modifierFlags.isDisjoint(with: [.command, .option, .control]) else {
            return super.keyDown(with: event)
        }
        let handled: Bool =
            switch event.keyCode {
            case 36, 76: controller.openSelectedRow()  // Return, Enter
            case 123: controller.moveFocus(by: -1)  // ←
            case 124: controller.moveFocus(by: 1)  // →
            case 53: controller.clearFocus()  // Esc
            default: false
            }
        if !handled { super.keyDown(with: event) }
    }
}

/// The hairline between pinned and scrolling columns. A plain view: an `NSBox` separator's intrinsic height would
/// make SwiftUI size the whole grid to it.
final class GridDivider: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        bounds.fill()
    }
}

/// A pill-shaped button for an object or array value: the value's preview and a chevron, on a light fill.
final class GridChipButton: NSButton {
    /// Room between a chip and its cell's sides.
    static let cellInset: CGFloat = 2

    /// A chip as the grid shows it (and measures it): borderless, its text followed by a small chevron.
    static func make(target: AnyObject?, action: Selector?) -> GridChipButton {
        let chip = GridChipButton(title: "", target: target, action: action)
        chip.isBordered = false
        chip.image = NSImage(systemSymbolName: "chevron.forward", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 8, weight: .semibold))
        chip.imagePosition = .imageTrailing
        chip.contentTintColor = .secondaryLabelColor
        chip.lineBreakMode = .byTruncatingTail
        return chip
    }

    override var intrinsicContentSize: NSSize {
        let size = super.intrinsicContentSize
        return NSSize(width: size.width + Spacing.m, height: size.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        (isHighlighted ? NSColor.tertiarySystemFill : NSColor.quaternarySystemFill).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        super.draw(dirtyRect)
    }
}

/// A table cell whose text is drawn in its value's color, and in the selected-text color on an emphasized (selected,
/// focused) row: a type color on the accent highlight was hard to read, blue on blue all but invisible in light mode.
class ValueCellView: NSTableCellView {
    /// The text's color on a row that isn't emphasized.
    var valueColor: NSColor = .labelColor {
        didSet { applyTextColor() }
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyTextColor() }
    }

    /// The color the text is drawn in now.
    var textColor: NSColor {
        backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : valueColor
    }

    func applyTextColor() {
        textField?.textColor = textColor
    }
}

/// A grid cell: a label or an object/array chip, outlined while it's the focused cell.
final class GridCellView: ValueCellView {
    var chip: NSButton?
    private var chipText = ""
    private var chipFont = NSFont.systemFont(ofSize: NSFont.systemFontSize)

    /// Shows `text` on the chip, in the value's color (or the selected-text color, as for labels).
    func setChip(_ text: String, font: NSFont, color: NSColor) {
        chipText = text
        chipFont = font
        valueColor = color
    }

    override func applyTextColor() {
        super.applyTextColor()
        guard let chip else { return }
        chip.attributedTitle = NSAttributedString(
            string: chipText, attributes: [.font: chipFont, .foregroundColor: textColor])
        chip.contentTintColor =
            backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
    }
    var isFocusedCell = false {
        didSet {
            guard isFocusedCell != oldValue else { return }
            needsDisplay = true
            setAccessibilitySelected(isFocusedCell)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard isFocusedCell else { return }
        // On a selected row the accent fill is behind us: outline in the selected text color instead.
        let color: NSColor =
            backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .keyboardFocusIndicatorColor
        color.setStroke()
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 3, yRadius: 3)
        path.lineWidth = 2
        path.stroke()
    }
}
