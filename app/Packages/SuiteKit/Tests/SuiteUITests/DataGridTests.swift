import AppKit
import SnapshotTesting
import SuiteDesign
import SuiteTestSupport
import SwiftUI
import Testing

@testable import SuiteUI

private let columns = [
    GridColumn(id: "_id", title: "_id", width: 200),
    GridColumn(id: "name", title: "name"),
    GridColumn(id: "age", title: "age", width: 60, isNumeric: true),
]

private func sampleData(revision: Int = 1, rows: Int = 3) -> GridData {
    GridData(
        revision: revision, columns: columns,
        rows: (0..<rows).map { i in
            [
                GridCell(text: "65000000000000000000000\(i)", kind: .identifier),
                i == 1 ? nil : GridCell(text: "User \(i)", kind: .string),
                GridCell(text: "\(20 + i)", kind: .number),
            ]
        },
        rowIDs: (0..<rows).map { "id-\($0)" })
}

@MainActor
private func makeController(_ data: GridData = sampleData()) -> DataGridController {
    let controller = DataGridController()
    controller.apply(data)
    controller.view.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
    controller.view.layoutSubtreeIfNeeded()
    return controller
}

@MainActor
private func cell(_ controller: DataGridController, row: Int, column: Int) -> NSTableCellView? {
    controller.tableView(controller.tableView, viewFor: controller.tableView.tableColumns[column], row: row)
        as? NSTableCellView
}

private func testPasteboard() -> NSPasteboard {
    NSPasteboard(name: NSPasteboard.Name("bison-test-\(UUID().uuidString)"))
}

private func testDefaults() -> (UserDefaults, String) {
    let name = "bison.tests.grid.\(UUID().uuidString)"
    return (UserDefaults(suiteName: name) ?? .standard, name)
}

private func key(_ code: UInt16, _ characters: String) -> NSEvent {
    NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
        characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
}

@MainActor
@Test("columns and rows come from the data; unchanged revisions don't reload", .spec("DOC-01"))
func applyAndReload() {
    let controller = makeController()
    #expect(controller.tableView.tableColumns.map(\.identifier.rawValue) == ["_id", "name", "age"])
    #expect(controller.numberOfRows(in: controller.tableView) == 3)
    #expect(controller.reloadCount == 1)
    controller.apply(sampleData())  // same revision
    #expect(controller.reloadCount == 1)
    controller.apply(sampleData(revision: 2, rows: 5))
    #expect(controller.reloadCount == 2)
    #expect(controller.numberOfRows(in: controller.tableView) == 5)
}

@MainActor
@Test("an older revision never replaces newer rows when revisions only grow", .spec("DOC-01"))
func olderRevisionsIgnored() {
    let ordered = makeController(sampleData(revision: 5, rows: 5))
    ordered.ignoresOlderRevisions = true
    ordered.apply(sampleData(revision: 4, rows: 2))  // a late, older page
    #expect(ordered.data.revision == 5 && ordered.numberOfRows(in: ordered.tableView) == 5)
    ordered.apply(sampleData(revision: 6, rows: 1))
    #expect(ordered.numberOfRows(in: ordered.tableView) == 1)

    // Content-hash revisions aren't ordered: any different revision is new content.
    let hashed = makeController(sampleData(revision: 5, rows: 5))
    hashed.apply(sampleData(revision: -3, rows: 2))
    #expect(hashed.numberOfRows(in: hashed.tableView) == 2)
}

@MainActor
@Test("columns are added, removed and reordered to match the data", .spec("DOC-01"))
func columnSync() {
    let controller = makeController()
    controller.apply(
        GridData(
            revision: 2,
            columns: [
                GridColumn(id: "age", title: "Age"), GridColumn(id: "_id", title: "_id"),
                GridColumn(id: "email", title: "email"),
            ],
            rows: []))
    #expect(controller.tableView.tableColumns.map(\.identifier.rawValue) == ["age", "_id", "email"])
    #expect(controller.tableView.tableColumns.first?.title == "Age")
}

@MainActor
@Test(
    "cells show text, type color, numeric alignment, and a spoken label; missing fields are marked",
    .spec("DOC-01", "UI-06"))
func cellContents() throws {
    let controller = makeController()
    let name = try #require(cell(controller, row: 0, column: 1))
    #expect(name.textField?.stringValue == "User 0")
    #expect(name.accessibilityLabel() == "name: User 0")
    // One line per cell whatever the text holds: rows have a fixed height.
    #expect(name.textField?.usesSingleLineMode == true && name.textField?.maximumNumberOfLines == 1)
    let age = try #require(cell(controller, row: 0, column: 2))
    #expect(age.textField?.alignment == .right)
    let missing = try #require(cell(controller, row: 1, column: 1))
    #expect(missing.textField?.stringValue == "")
    #expect(missing.accessibilityLabel()?.contains("missing") == true)
    #expect(controller.tableView(controller.tableView, viewFor: nil, row: 0) == nil)
    #expect(controller.tableView(controller.tableView, viewFor: controller.tableView.tableColumns[0], row: 99) == nil)
}

@MainActor
@Test(
    "new columns fit their title and widest values, up to a limit; without rows they keep their width", .spec("DOC-01"))
func fittedColumnWidths() throws {
    let fitted = [
        GridColumn(id: "date", title: "date"), GridColumn(id: "big", title: "big", width: 90, isNumeric: true),
        GridColumn(id: "note", title: "note"), GridColumn(id: "a_long_field_name", title: "a_long_field_name"),
    ]
    let values = ["2026-04-01T00:00:00.000Z", "9007199254740993", String(repeating: "w", count: 300), "x"]
    let controller = makeController(
        GridData(
            revision: 1, columns: fitted,
            rows: [
                values.map { GridCell(text: $0, kind: .string) },
                [nil, GridCell(text: "1", kind: .number), nil, nil],
            ]))
    let widths = controller.tableView.tableColumns.map(\.width)
    // A date and an Int64 show whole: each label fits inside its cell's 2 pt insets.
    for column in 0..<2 {
        let field = try #require(cell(controller, row: 0, column: column)?.textField)
        #expect(
            field.intrinsicContentSize.width <= widths[column] - 4, "column \(column) cuts off \(field.stringValue)")
    }
    #expect(widths[2] == DataGridController.maxFittedWidth)
    // A title longer than the values sets the width.
    let header = controller.tableView.tableColumns[3].headerCell.font ?? .systemFont(ofSize: NSFont.systemFontSize)
    #expect(widths[3] > ("a_long_field_name" as NSString).size(withAttributes: [.font: header]).width)

    let empty = makeController(GridData(revision: 1, columns: fitted, rows: []))
    #expect(empty.tableView.tableColumns[1].width == 90)
}

// QA 2026-11-16 B5: a column fitted to "failed" cut "shipped" short in the next result.
@MainActor
@Test("a column nobody resized widens for a later result's wider values, and never narrows", .spec("DOC-01"))
func columnsWidenForLaterResults() throws {
    let columns = [GridColumn(id: "status", title: "status"), GridColumn(id: "email", title: "email")]
    func data(_ revision: Int, _ status: String, _ email: String) -> GridData {
        GridData(
            revision: revision, columns: columns,
            rows: [[GridCell(text: status, kind: .string), GridCell(text: email, kind: .string)]])
    }
    let controller = makeController(data(1, "failed", "user9@example.com"))
    let first = controller.tableView.tableColumns.map(\.width)
    controller.apply(data(2, "partially_refunded", "user10@example.com"))
    let second = controller.tableView.tableColumns.map(\.width)
    #expect(second[0] > first[0] && second[1] > first[1])
    for column in 0..<2 {
        let field = try #require(cell(controller, row: 0, column: column)?.textField)
        #expect(field.intrinsicContentSize.width <= second[column] - 4)
    }
    controller.apply(data(3, "ok", "a@b.c"))
    #expect(controller.tableView.tableColumns.map(\.width) == second)
    // A width the person chose stays as it is.
    controller.tableView.tableColumns[0].width = 50
    controller.apply(data(4, "partially_refunded", "a@b.c"))
    #expect(controller.tableView.tableColumns[0].width == 50)
}

@MainActor
@Test("a selected row's values read in the selected-text color, not their type colors on the highlight", .spec("UI-06"))
func selectedRowText() throws {
    let controller = makeController()
    let id = try #require(cell(controller, row: 0, column: 0) as? GridCellView)
    #expect(id.textField?.textColor == ValueTypePalette.nsColor(for: .identifier))
    id.backgroundStyle = .emphasized
    #expect(id.textField?.textColor == .alternateSelectedControlTextColor)
    id.backgroundStyle = .normal  // an unfocused grid's gray selection keeps the colors
    #expect(id.textField?.textColor == ValueTypePalette.nsColor(for: .identifier))
}

@MainActor
@Test("rows shorter than the column list render the extra columns as missing")
func raggedRows() throws {
    let controller = makeController(
        GridData(revision: 1, columns: columns, rows: [[GridCell(text: "x", kind: .string)]]))
    #expect(try #require(cell(controller, row: 0, column: 2)).textField?.stringValue == "")
}

@MainActor
@Test("selection is reported and can be set without echoing out-of-range rows")
func selection() {
    let controller = makeController()
    var reported: IndexSet = []
    controller.onSelectionChange = { reported = $0 }
    controller.select([0, 2, 42])
    #expect(controller.tableView.selectedRowIndexes == [0, 2])
    #expect(reported == [0, 2])
    reported = []
    controller.select([0, 2])  // no change → no extra callback
    #expect(reported.isEmpty)
}

@MainActor
@Test(
    "double-clicking the header or below the rows does nothing; Return opens the selected row", .spec("UI-06"))
func openRow() {
    let controller = makeController()
    var opened: [Int] = []
    controller.onOpen = { opened.append($0) }
    controller.onEditCell = { _ in Issue.record("a header double-click must not edit") }
    controller.select([1])
    // A double-click on a column header: no clicked row, a clicked column (L22).
    controller.doubleClicked(row: -1, column: 1, in: controller.tableView)
    controller.openClickedRow(controller.tableView)  // no click at all
    #expect(opened.isEmpty)
    controller.doubleClicked(row: 2, column: -1, in: controller.tableView)
    #expect(opened == [2])
    controller.tableView.keyDown(with: key(36, "\r"))  // Return
    #expect(opened == [2, 1])
    controller.select([0, 1])
    #expect(!controller.openSelectedRow())  // several rows: nothing to open
}

@MainActor
@Test("copy puts the selected rows' exact values on the pasteboard, defusing formulas", .spec("DOC-06"))
func copyRows() {
    let data = GridData(
        revision: 1, columns: columns,
        rows: [
            [
                GridCell(text: "650000000000000000000000", kind: .identifier),
                GridCell(text: "A long na…", kind: .string, copyText: "A long name\twith a tab"),
                GridCell(text: "-5", kind: .number),
            ],
            [
                GridCell(text: "{ 2 fields }", kind: .object, copyText: "{ a: 1, b: 2 }"),
                GridCell(text: "=HYPERLINK(\"x\")", kind: .string),
                GridCell(text: "21", kind: .number),
            ],
        ])
    let controller = makeController(data)
    let pasteboard = testPasteboard()
    controller.pasteboard = pasteboard
    let copyItem = NSMenuItem(title: "Copy", action: #selector(DataGridController.copy(_:)), keyEquivalent: "c")
    #expect(!controller.validateMenuItem(copyItem))
    controller.copy(nil)  // nothing selected: no-op
    #expect(pasteboard.string(forType: .string) == nil)
    controller.select([0, 1])
    #expect(controller.validateMenuItem(copyItem))
    #expect(controller.validateMenuItem(NSMenuItem(title: "Other", action: nil, keyEquivalent: "")))
    controller.copy(nil)
    // Never the shortened preview; a formula-like string gets a quote, a negative number doesn't.
    #expect(
        pasteboard.string(forType: .string)
            == "650000000000000000000000\tA long name with a tab\t-5\n{ a: 1, b: 2 }\t'=HYPERLINK(\"x\")\t21")
    controller.copyText = { rows in "rows: \(Array(rows))" }
    controller.copy(nil)
    #expect(pasteboard.string(forType: .string) == "rows: [0, 1]")
    #expect(DataGridController.tsvField("@cmd\nnext") == "'@cmd next")
    #expect(DataGridController.tsvField("+1", defusingFormulas: false) == "+1")
}

@MainActor
@Test("changing the data font size resizes rows")
func fontSize() {
    let controller = makeController()
    let before = controller.tableView.rowHeight
    controller.dataFontSize = DataFontSize(18)
    #expect(controller.tableView.rowHeight > before)
    #expect(controller.pinnedTableView.rowHeight == controller.tableView.rowHeight)
    controller.dataFontSize = DataFontSize(18)  // unchanged: no-op
}

@MainActor
@Test("the SwiftUI wrapper renders the grid", .tags(.snapshot), arguments: SnapshotAppearance.allCases)
func gridSnapshot(appearance: SnapshotAppearance) {
    var selection: IndexSet = [1]
    let binding = Binding(get: { selection }, set: { selection = $0 })
    let grid = DataGrid(data: sampleData(rows: 6), selection: binding)
    assertHostedSnapshot(
        of: grid, size: CGSize(width: 520, height: 180), appearance: appearance, as: .image(perceptualPrecision: 0.98),
        named: appearance.rawValue)
}

@MainActor
private func editableController() -> (DataGridController, NSWindow) {
    let data = GridData(
        revision: 1, columns: columns,
        rows: [
            [
                GridCell(text: "6500…", kind: .identifier),
                GridCell(text: "\"Ann\"", kind: .string, editText: "Ann"),
                GridCell(text: "20", kind: .number, editText: "20"),
            ]
        ],
        rowIDs: ["doc-ann"])
    let controller = makeController(data)
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 600, height: 200), styleMask: [.titled], backing: .buffered, defer: false
    )
    window.contentView = controller.view
    controller.tableView.layoutSubtreeIfNeeded()
    return (controller, window)
}

/// The on-screen cell's field (asking the delegate again would reconfigure it).
@MainActor
private func liveField(_ controller: DataGridController, row: Int, column: Int) -> NSTextField? {
    (controller.tableView.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTableCellView)?.textField
}

@MainActor
private func endEditing(_ controller: DataGridController, _ field: NSTextField, _ movement: NSTextMovement? = nil) {
    controller.controlTextDidEndEditing(
        Notification(
            name: NSControl.textDidEndEditingNotification, object: field,
            userInfo: movement.map { ["NSTextMovement": $0.rawValue] }))
}

@MainActor
@Test(
    "inline edits start on editable cells, report changed text with the row's identity, and ignore cancel",
    .spec("EDT-04"))
func inlineEditing() throws {
    let (controller, _) = editableController()
    var edits: [GridCellEdit] = []
    #expect(!controller.beginEditing(row: 0, column: 1))  // editing is off without a handler
    controller.onEditCell = { edits.append($0) }
    #expect(!controller.beginEditing(row: 0, column: 0))  // not editable (no edit text)
    #expect(!controller.beginEditing(row: 5, column: 1))
    #expect(controller.beginEditing(row: 0, column: 1))
    let field = try #require(liveField(controller, row: 0, column: 1))
    #expect(field.stringValue == "Ann" && field.isEditable)
    field.stringValue = "Bea"
    endEditing(controller, field, .return)
    #expect(edits == [GridCellEdit(cell: GridCellRef(row: 0, rowID: "doc-ann", column: "name"), text: "Bea")])
    #expect(edits.first?.row == 0 && edits.first?.rowID == "doc-ann" && edits.first?.column == "name")
    #expect(field.stringValue == "\"Ann\"" && !field.isEditable)  // back to the display text until reload

    #expect(controller.beginEditing(row: 0, column: 2))
    let age = try #require(liveField(controller, row: 0, column: 2))
    age.stringValue = "99"
    endEditing(controller, age, .cancel)
    #expect(edits.count == 1)  // Esc cancels
    #expect(controller.beginEditing(row: 0, column: 2))
    endEditing(controller, age)
    #expect(edits.count == 1)  // unchanged text isn't an edit
    endEditing(controller, age)
}

@MainActor
@Test("Esc ends an inline edit for good: the field can't commit into that cell later", .spec("EDT-04"))
func escEndsTheEditCompletely() throws {
    let (controller, window) = editableController()
    var edits: [GridCellEdit] = []
    controller.onEditCell = { edits.append($0) }
    #expect(controller.beginEditing(row: 0, column: 1))
    let field = try #require(liveField(controller, row: 0, column: 1))
    let editor = try #require(field.currentEditor() as? NSTextView)
    field.stringValue = "Typed, then given up"
    // Esc as AppKit delivers it: a command to the field's delegate. A view-based table sends no end-of-editing
    // notification for it, so the controller has to end the edit itself.
    #expect(controller.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
    #expect(controller.editingCell == nil && !field.isEditable && field.delegate == nil)
    #expect(field.stringValue == "\"Ann\"")

    // Whatever ends on that field afterwards isn't an edit of the cell.
    field.stringValue = "Another row's text"
    endEditing(controller, field, .return)
    #expect(edits.isEmpty)
    // Other commands aren't swallowed, and another field's Esc isn't this edit's.
    #expect(controller.beginEditing(row: 0, column: 1))
    let again = try #require(field.currentEditor() as? NSTextView)
    #expect(!controller.control(field, textView: again, doCommandBy: #selector(NSResponder.insertNewline(_:))))
    #expect(
        !controller.control(NSTextField(), textView: again, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
    #expect(controller.editingCell != nil)
    withExtendedLifetime(window) {}
}

@MainActor
@Test("a cell view reused for another cell never arrives editable", .spec("EDT-04"))
func reusedCellViewsAreNotEditable() throws {
    let (controller, window) = editableController()
    controller.onEditCell = { _ in }
    let field = try #require(liveField(controller, row: 0, column: 2))
    // A field left editable (as Esc used to leave it) and handed out again by the table.
    field.isEditable = true
    field.delegate = controller
    controller.tableView.reloadData()
    let reused = try #require(liveField(controller, row: 0, column: 2))
    #expect(!reused.isEditable && reused.delegate == nil)
    withExtendedLifetime(window) {}
}

@MainActor
@Test("an edit whose field no longer sits in its cell isn't committed", .spec("EDT-04"))
func editFromAMovedFieldIsDropped() throws {
    let (controller, window) = editableController()
    var edits: [GridCellEdit] = []
    controller.onEditCell = { edits.append($0) }
    #expect(controller.beginEditing(row: 0, column: 1))
    let field = try #require(liveField(controller, row: 0, column: 1))
    field.stringValue = "Bea"
    // The field ends up somewhere else in the table before the edit ends.
    controller.tableView.moveColumn(1, toColumn: 2)
    #expect(controller.editingCell != nil)
    endEditing(controller, field, .return)
    #expect(edits.isEmpty && controller.editingCell == nil)
    withExtendedLifetime(window) {}
}

@MainActor
@Test("an inline edit in progress when new rows arrive is dropped, never written to another row", .spec("EDT-04"))
func editAbortedByNewRows() throws {
    let (controller, window) = editableController()
    var edits: [GridCellEdit] = []
    controller.onEditCell = { edits.append($0) }
    #expect(controller.beginEditing(row: 0, column: 1))
    let field = try #require(liveField(controller, row: 0, column: 1))
    field.stringValue = "Typed for Ann"
    // The next page arrives (Next Page, ⌘↩, an agent's show_query) while the field is still being edited.
    controller.apply(
        GridData(
            revision: 2, columns: columns,
            rows: [
                [
                    GridCell(text: "6501…", kind: .identifier),
                    GridCell(text: "\"Zed\"", kind: .string, editText: "Zed"),
                    GridCell(text: "40", kind: .number, editText: "40"),
                ]
            ],
            rowIDs: ["doc-zed"]))
    #expect(controller.editingCell == nil && !field.isEditable)
    #expect(window.firstResponder === controller.tableView)
    endEditing(controller, field, .return)  // the field editor's late end-of-editing
    #expect(edits.isEmpty)
}

@MainActor
@Test("double-click edits an editable cell, otherwise opens the row")
func doubleClickEditsOrOpens() {
    let (controller, _) = editableController()
    var opened: [Int] = []
    controller.onOpen = { opened.append($0) }
    controller.onEditCell = { _ in }
    controller.doubleClicked(row: 0, column: 0, in: controller.tableView)  // _id has no edit text: opens
    #expect(opened == [0] && controller.editingCell == nil)
    controller.doubleClicked(row: 0, column: 1, in: controller.tableView)
    #expect(opened == [0] && controller.editingCell?.column == 1)
}

@MainActor
@Test("the context menu lists the clicked cell's commands, then the rows'", .spec("DOC-06"))
func contextMenu() throws {
    let (controller, _) = editableController()
    let menu = try #require(controller.tableView.menu)
    controller.menuNeedsUpdate(menu)
    #expect(menu.items.isEmpty)  // no commands
    var acted: [IndexSet] = []
    controller.menuItems = { rows in
        [
            GridMenuItem(title: "Edit") { acted.append($0) }, .separator,
            GridMenuItem(title: "Delete", isDestructive: true) { _ in },
        ]
    }
    controller.menuNeedsUpdate(menu)
    #expect(menu.items.isEmpty)  // nothing selected
    controller.tableView.selectRowIndexes([0], byExtendingSelection: false)
    controller.menuNeedsUpdate(menu)
    #expect(menu.items.map(\.title) == ["Edit", "", "Delete"])
    #expect(menu.items[1].isSeparatorItem)
    controller.performMenuItem(menu.items[0])
    #expect(acted == [[0]])
    controller.performMenuItem(NSMenuItem())

    var copied: [GridCellRef] = []
    controller.cellMenuItems = { cell in [GridMenuItem(title: "Copy Value") { _ in copied.append(cell) }] }
    let clicked = GridCellRef(row: 0, rowID: "doc-ann", column: "name")
    let items = controller.rowMenuItems(rows: [0], clickedCell: clicked)
    #expect(items.map(\.title) == ["Copy Value", "", "Edit", "", "Delete"])
    #expect(controller.focusedCell == clicked)  // ⌘C now copies what the menu acted on
    controller.performMenuItem(items[0])
    #expect(copied == [clicked])
    controller.menuItems = nil
    #expect(controller.rowMenuItems(rows: [0], clickedCell: clicked).map(\.title) == ["Copy Value"])
    #expect(controller.rowMenuItems(rows: [], clickedCell: clicked).isEmpty)
}

@Test("secrets are copied as plain text marked concealed and transient")
func secretPasteboard() {
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("bison.test.\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    SecretPasteboard.copy("s3cret", to: pasteboard)
    #expect(pasteboard.string(forType: .string) == "s3cret")
    #expect(pasteboard.types?.contains(SecretPasteboard.concealedType) == true)
    #expect(pasteboard.types?.contains(SecretPasteboard.transientType) == true)
}

// MARK: - Focused cell (DOC-06)

@MainActor
@Test("clicking a cell focuses it; ⌘C then copies that cell; arrows move it and Esc clears it", .spec("DOC-06"))
func focusedCellCopy() throws {
    let controller = makeController()
    let pasteboard = testPasteboard()
    controller.pasteboard = pasteboard
    controller.select([0])
    controller.clicked(row: 0, column: 1, in: controller.tableView)
    let focused = GridCellRef(row: 0, rowID: "id-0", column: "name")
    #expect(controller.focusedCell == focused)
    let view = try #require(controller.tableView.view(atColumn: 1, row: 0, makeIfNecessary: true) as? GridCellView)
    #expect(view.isFocusedCell && view.isAccessibilitySelected())

    controller.copy(nil)
    #expect(pasteboard.string(forType: .string) == "User 0")  // the exact cell, not the row
    var asked: [GridCellRef] = []
    controller.copyCell = { cell in
        asked.append(cell)
        return "copied \(cell.column)"
    }
    controller.copy(nil)
    #expect(pasteboard.string(forType: .string) == "copied name" && asked == [focused])

    controller.tableView.keyDown(with: key(124, ""))  // →
    #expect(controller.focusedCell?.column == "age")
    controller.tableView.keyDown(with: key(124, ""))  // stays on the last column
    #expect(controller.focusedCell?.column == "age")
    controller.tableView.keyDown(with: key(123, ""))  // ←
    #expect(controller.focusedCell?.column == "name")
    // Another single row (↑ ↓) keeps the column.
    controller.tableView.selectRowIndexes([2], byExtendingSelection: false)
    #expect(controller.focusedCell == GridCellRef(row: 2, rowID: "id-2", column: "name"))
    controller.tableView.keyDown(with: key(53, "\u{1b}"))  // Esc
    #expect(controller.focusedCell == nil)
    #expect(!controller.clearFocus())
    controller.copyCell = nil
    controller.copy(nil)
    #expect(pasteboard.string(forType: .string) == "650000000000000000000002\tUser 2\t22")  // rows again

    // With no focused cell, → focuses the first column and ← the last.
    #expect(controller.moveFocus(by: -1) && controller.focusedCell?.column == "age")
    // Several rows can't have a focused cell.
    controller.tableView.selectRowIndexes([0, 1], byExtendingSelection: false)
    #expect(controller.focusedCell == nil)
    #expect(!controller.moveFocus(by: 1))
    // A click that selected several rows, or one on the header, focuses nothing.
    controller.clicked(row: 0, column: 1, in: controller.tableView)
    #expect(controller.focusedCell == nil)
    controller.select([0])
    controller.clicked(row: 0, column: 1, in: controller.tableView)
    controller.clicked(row: -1, column: 2, in: controller.tableView)
    #expect(controller.focusedCell?.column == "name")
    // New rows drop the focus.
    controller.apply(sampleData(revision: 2))
    #expect(controller.focusedCell == nil)
}

// MARK: - Column layout (DOC-01)

@Test("a layout shows the user's order, hides and pins columns, and places new columns naturally", .spec("DOC-01"))
func layoutArrangement() {
    let all = ["_id", "name", "age", "email"].map { GridColumn(id: $0, title: $0) }
    var layout = GridColumnLayout(order: ["age", "_id", "name"], hidden: ["email"], pinned: ["name"])
    var arranged = layout.arrange(all)
    #expect(arranged.pinned.map(\.id) == ["name"])
    #expect(arranged.main.map(\.id) == ["age", "_id"])
    layout = GridColumnLayout(order: ["age", "_id"])
    arranged = layout.arrange(all)  // name and email aren't known: they keep their natural places
    #expect(arranged.main.map(\.id) == ["age", "name", "_id", "email"])
    #expect(GridColumnLayout.refill(["a", "x", "b"], known: ["b", "a"]) == ["b", "x", "a"])

    layout.reorder(to: ["email", "age", "_id"])  // a drag; email wasn't placed before
    #expect(layout.order == ["email", "age", "_id"])
    layout.reorder(to: ["_id", "email"])  // age isn't shown now: it keeps its slot
    #expect(layout.order == ["_id", "age", "email"])
}

@Test("a saved layout decodes even when it lacks newer keys")
func layoutDecoding() throws {
    let decoded = try JSONDecoder().decode(GridColumnLayout.self, from: Data(#"{"hidden":["a"]}"#.utf8))
    #expect(decoded == GridColumnLayout(hidden: ["a"]))
    let round = try JSONDecoder().decode(
        GridColumnLayout.self,
        from: JSONEncoder().encode(GridColumnLayout(order: ["b"], widths: ["b": 90], hidden: [], pinned: ["c"])))
    #expect(round.widths == ["b": 90] && round.pinned == ["c"] && round.order == ["b"])
}

@MainActor
@Test("the header menu hides, shows, pins and unpins columns", .spec("DOC-01"))
func headerMenu() throws {
    let controller = makeController()
    var items = controller.headerMenuItems(forColumn: "name")
    #expect(items.map(\.title) == ["Pin Column", "Hide Column", "", "Show All Columns"])
    #expect(items[3].action == nil)  // nothing hidden yet
    controller.hideColumnFromMenu(items[1])
    #expect(controller.visibleColumnIDs == ["_id", "age"])
    controller.togglePinned(controller.headerMenuItems(forColumn: "age")[0])
    #expect(controller.pinnedTableView.tableColumns.map(\.identifier.rawValue) == ["age"])
    #expect(controller.tableView.tableColumns.map(\.identifier.rawValue) == ["_id"])
    #expect(!controller.pinnedScrollView.isHidden)
    #expect(controller.visibleColumnIDs == ["age", "_id"])  // pinned first
    items = controller.headerMenuItems(forColumn: "age")
    #expect(items[0].title == "Unpin Column")
    controller.hideColumn("_id")
    controller.hideColumn("age")  // the last visible column can't be hidden
    #expect(controller.visibleColumnIDs == ["age"])
    #expect(controller.headerMenuItems(forColumn: "age")[1].action == nil)
    controller.showAllColumnsFromMenu(controller.headerMenuItems(forColumn: "age")[3])
    controller.togglePinned(controller.headerMenuItems(forColumn: "age")[0])
    #expect(controller.visibleColumnIDs == ["_id", "name", "age"] && controller.pinnedScrollView.isHidden)
    controller.showAllColumns()  // nothing hidden: no-op
    controller.setPinned(false, column: "age")  // not pinned: no-op
    controller.hideColumn("nope")
    #expect(controller.layout.hidden.isEmpty)
}

@MainActor
@Test("pinned columns stay put while the rows scroll and select together", .spec("DOC-01"))
func pinnedTableFollowsMain() throws {
    let controller = makeController(sampleData(rows: 200))
    controller.setPinned(true, column: "_id")
    controller.view.layoutSubtreeIfNeeded()
    var reported: [IndexSet] = []
    controller.onSelectionChange = { reported.append($0) }

    controller.tableView.selectRowIndexes([7], byExtendingSelection: false)
    #expect(controller.pinnedTableView.selectedRowIndexes == [7] && reported == [[7]])
    controller.pinnedTableView.selectRowIndexes([3, 4], byExtendingSelection: false)
    #expect(controller.tableView.selectedRowIndexes == [3, 4] && reported.last == [3, 4])
    controller.select([9])
    #expect(controller.pinnedTableView.selectedRowIndexes == [9])

    controller.scrollView.contentView.scroll(to: NSPoint(x: 0, y: 300))
    #expect(controller.pinnedScrollView.contentView.bounds.origin.y == 300)
    controller.pinnedScrollView.contentView.scroll(to: NSPoint(x: 0, y: 120))
    #expect(controller.scrollView.contentView.bounds.origin.y == 120)

    let pinnedCell = try #require(
        controller.tableView(
            controller.pinnedTableView, viewFor: controller.pinnedTableView.tableColumns[0], row: 3)
            as? NSTableCellView)
    #expect(pinnedCell.textField?.stringValue == "650000000000000000000003")
    // Resizing a pinned column widens the frozen area.
    let before = controller.pinnedScrollView.frame.width
    controller.pinnedTableView.tableColumns[0].width += 50
    controller.view.layoutSubtreeIfNeeded()
    #expect(controller.pinnedScrollView.frame.width == before + 50)
}

@MainActor
@Test("order, widths, hidden and pinned columns are saved per name and restored", .spec("DOC-01"))
func layoutPersistence() throws {
    let (defaults, suite) = testDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = makeController()
    first.defaults = defaults
    first.autosaveName = "conn.qa_shop.orders"
    first.tableView.moveColumn(2, toColumn: 0)  // drag age to the front
    first.tableView.tableColumns[1].width = 250  // _id, now second
    first.hideColumn("name")
    first.setPinned(true, column: "age")
    #expect(first.layout.order == ["age", "_id", "name"] && first.layout.widths["_id"] == 250)

    let second = DataGridController()
    second.defaults = defaults
    second.autosaveName = "conn.qa_shop.orders"
    second.apply(sampleData())
    #expect(second.pinnedTableView.tableColumns.map(\.identifier.rawValue) == ["age"])
    #expect(second.tableView.tableColumns.map(\.identifier.rawValue) == ["_id"])
    #expect(second.tableView.tableColumns.first?.width == 250)

    // Another collection has its own layout; switching to it applies it to the rows on screen.
    second.autosaveName = "conn.qa_shop.users"
    #expect(second.visibleColumnIDs == ["_id", "name", "age"])
    // Without a name nothing is saved.
    let unsaved = makeController()
    unsaved.defaults = defaults
    unsaved.hideColumn("age")
    #expect(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("DataGrid.layout.") }.count == 1)
}

@MainActor
@Test("a header's menu finds the right-clicked column, pinned or not", .spec("DOC-01"))
func headerMenuColumnResolution() throws {
    let controller = makeController()
    controller.setPinned(true, column: "age")
    controller.view.layoutSubtreeIfNeeded()
    let main = controller.tableView
    // The pointer over the main header's second column ("_id" is 200 wide), nowhere over the pinned one.
    #expect(controller.headerMenuColumn { $0 === main ? NSPoint(x: 220, y: 5) : nil } == "name")
    #expect(controller.headerMenuColumn { $0 === main ? nil : NSPoint(x: 5, y: 5) } == "age")
    #expect(controller.headerMenuColumn { _ in NSPoint(x: 5, y: 500) } == nil)  // below the headers
    #expect(controller.headerMenuColumn { _ in nil } == nil)
    // Outside a window there's no pointer: the menu stays empty.
    let headerMenu = try #require(main.headerView?.menu)
    controller.menuNeedsUpdate(headerMenu)
    #expect(headerMenu.items.isEmpty)
}

@MainActor
@Test("right-clicking a row outside the selection selects it and offers its cell's commands", .spec("DOC-06"))
func rightClickSelects() {
    let controller = makeController()
    controller.menuItems = { _ in [GridMenuItem(title: "Delete") { _ in }] }
    controller.cellMenuItems = { cell in [GridMenuItem(title: "Copy \(cell.column)") { _ in }] }
    controller.select([0])
    let items = controller.rowMenuItems(rightClicked: 2, column: 1, in: controller.tableView)
    #expect(controller.tableView.selectedRowIndexes == [2])
    #expect(items.map(\.title) == ["Copy name", "", "Delete"])
    #expect(controller.focusedCell == GridCellRef(row: 2, rowID: "id-2", column: "name"))
    // A right-click on the selection keeps it; one below the rows acts on the selection without a cell.
    controller.select([0, 1])
    #expect(controller.rowMenuItems(rightClicked: 1, column: 1, in: controller.tableView).map(\.title) == ["Delete"])
    #expect(controller.rowMenuItems(rightClicked: -1, column: -1, in: controller.tableView).map(\.title) == ["Delete"])
    #expect(controller.tableView.selectedRowIndexes == [0, 1])
}

@MainActor
@Test("pinned columns reorder by drag, and a saved width applies to a column already shown", .spec("DOC-01"))
func pinnedReorderAndSavedWidths() throws {
    let (defaults, suite) = testDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let controller = makeController()
    controller.defaults = defaults
    controller.setPinned(true, column: "_id")
    controller.setPinned(true, column: "age")
    controller.pinnedTableView.moveColumn(1, toColumn: 0)
    #expect(controller.layout.pinned == ["age", "_id"])

    defaults.set(
        try JSONEncoder().encode(GridColumnLayout(widths: ["name": 321])),
        forKey: DataGridController.layoutKeyPrefix + "wide")
    controller.autosaveName = "wide"
    #expect(controller.tableView.tableColumns.first { $0.identifier.rawValue == "name" }?.width == 321)
    // A layout that can't be read is ignored.
    defaults.set(Data("not json".utf8), forKey: DataGridController.layoutKeyPrefix + "broken")
    controller.autosaveName = "broken"
    #expect(controller.layout == GridColumnLayout())
}

@MainActor
@Test("with a legacy horizontal scroller, the pinned rows end where the scrolling ones do", .spec("DOC-01"))
func legacyScrollerInset() {
    let wide = (0..<12).map { GridColumn(id: "c\($0)", title: "c\($0)", width: 120) }
    let controller = makeController(
        GridData(
            revision: 1, columns: wide,
            rows: (0..<40).map { _ in wide.map { _ in GridCell(text: "x", kind: .string) } }))
    controller.setPinned(true, column: "c0")
    controller.scrollView.scrollerStyle = .legacy
    controller.scrollView.autohidesScrollers = false
    controller.view.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
    controller.view.layoutSubtreeIfNeeded()
    controller.viewDidLayout()
    #expect(controller.pinnedScrollView.contentInsets.bottom > 0)
}

@MainActor
@Test("modified arrow keys and clicks without a table are left alone")
func modifiedKeysAndStrayClicks() {
    let controller = makeController()
    controller.select([0])
    let commandRight = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: 0, context: nil,
        characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 124)!
    controller.tableView.keyDown(with: commandRight)
    #expect(controller.focusedCell == nil)
    controller.clickedCell(nil)
    controller.clickedCell(controller.tableView)  // no click recorded: nothing to focus
    #expect(controller.focusedCell == nil)
    GridMenuItem.separator.action([])
    var selection: IndexSet = []
    let grid = DataGrid(data: .empty, selection: Binding(get: { selection }, set: { selection = $0 }))
    grid.onOpen(0)  // the default does nothing
}

// MARK: - Drilling into nested values (DOC-01)

@MainActor
@Test("objects and arrays show as chips that drill in when the app supports it", .spec("DOC-01"))
func chipsDrillIn() throws {
    let data = GridData(
        revision: 1, columns: columns,
        rows: [
            [
                GridCell(text: "6500…", kind: .identifier),
                GridCell(text: "{ 3 fields }", kind: .object, copyText: "{ a: 1, b: 2, c: 3 }"),
                GridCell(text: "[2]", kind: .array, copyText: "[ 1, 2 ]"),
            ]
        ],
        rowIDs: ["doc-1"])
    let controller = makeController(data)
    let plain = try #require(cell(controller, row: 0, column: 1) as? GridCellView)
    #expect(plain.chip == nil && plain.textField?.stringValue == "{ 3 fields }")

    var drilled: [GridCellRef] = []
    controller.onDrillIn = { drilled.append($0) }
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 600, height: 200), styleMask: [.titled], backing: .buffered, defer: false
    )
    window.contentView = controller.view
    controller.tableView.layoutSubtreeIfNeeded()
    let chipCell = try #require(controller.tableView.view(atColumn: 2, row: 0, makeIfNecessary: true) as? GridCellView)
    let chip = try #require(chipCell.chip)
    #expect(chip.attributedTitle.string == "[2]")
    // On a selected row of the focused grid, the chip reads in the selected-text color, then its type's color again.
    chipCell.backgroundStyle = .emphasized
    #expect(
        chip.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
            == .alternateSelectedControlTextColor)
    chipCell.backgroundStyle = .normal
    #expect(
        chip.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
            == ValueTypePalette.nsColor(for: .array))
    #expect(chipCell.accessibilityLabel() == "age: [2]")
    #expect(chip.intrinsicContentSize.width > 0)
    chip.performClick(nil)
    #expect(drilled == [GridCellRef(row: 0, rowID: "doc-1", column: "age")])
    controller.chipClicked(NSButton())  // not in the grid: ignored
    #expect(drilled.count == 1)
    // Display-only: the chip draws its fill without a window server.
    chip.draw(chip.bounds)
    chipCell.isFocusedCell = true
    chipCell.draw(chipCell.bounds)
}

@MainActor
@Test("a column of objects or arrays starts as wide as its chips draw", .spec("DOC-01"))
func chipColumnsFitTheirChips() throws {
    let data = GridData(
        revision: 1, columns: [GridColumn(id: "address", title: "address"), GridColumn(id: "items", title: "items")],
        rows: [
            [GridCell(text: "{ 2 fields }", kind: .object), GridCell(text: "[1]", kind: .array)],
            [GridCell(text: "{ 1 field }", kind: .object), GridCell(text: "[3]", kind: .array)],
        ])
    let controller = DataGridController()
    controller.onDrillIn = { _ in }
    controller.apply(data)
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 600, height: 200), styleMask: [.titled], backing: .buffered, defer: false
    )
    window.contentView = controller.view
    controller.tableView.layoutSubtreeIfNeeded()
    for column in 0..<2 {
        let chipCell = try #require(
            controller.tableView.view(atColumn: column, row: 0, makeIfNecessary: true) as? GridCellView)
        chipCell.layoutSubtreeIfNeeded()
        let chip = try #require(chipCell.chip)
        // A guessed padding left these 3–5 pt short of the chip's own width.
        #expect(chip.frame.width >= chip.intrinsicContentSize.width, "\(chip.attributedTitle.string) is squeezed")
        #expect(chip.frame.maxX <= chipCell.bounds.width - GridChipButton.cellInset)
    }
    // No wider than that either: the widest chip and its insets set the column (its title is narrower).
    let widest = try #require(
        (controller.tableView.view(atColumn: 0, row: 0, makeIfNecessary: true) as? GridCellView)?.chip)
    #expect(
        controller.tableView.tableColumns[0].width
            == ceil(widest.intrinsicContentSize.width) + 2 * GridChipButton.cellInset)
}

@MainActor
@Test(
    "a grid with a pinned column, chips and a focused cell", .tags(.snapshot), .spec("DOC-01", "DOC-06"),
    arguments: SnapshotAppearance.allCases)
func pinnedSnapshot(appearance: SnapshotAppearance) {
    let (defaults, suite) = testDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let layout = GridColumnLayout(pinned: ["name"])
    defaults.set(try? JSONEncoder().encode(layout), forKey: DataGridController.layoutKeyPrefix + "pinned")
    let data = GridData(
        revision: 1,
        columns: columns + [GridColumn(id: "address", title: "address")],
        rows: (0..<6).map { i in
            [
                GridCell(text: "65000000000000000000000\(i)", kind: .identifier),
                GridCell(text: "User \(i)", kind: .string),
                GridCell(text: "\(20 + i)", kind: .number),
                GridCell(text: "{ 2 fields }", kind: .object),
            ]
        })
    struct Host: View {
        let data: GridData
        let defaults: UserDefaults
        @State var selection: IndexSet = [1]
        var body: some View {
            GridHost(data: data, defaults: defaults, selection: $selection)
        }
    }
    assertHostedSnapshot(
        of: Host(data: data, defaults: defaults), size: CGSize(width: 680, height: 180), appearance: appearance,
        as: .image(perceptualPrecision: 0.98), named: appearance.rawValue)
}

/// A `DataGrid` whose controller reads the layout from test defaults and has a focused cell.
private struct GridHost: NSViewControllerRepresentable {
    let data: GridData
    let defaults: UserDefaults
    @Binding var selection: IndexSet

    func makeNSViewController(context: Context) -> DataGridController {
        let controller = DataGridController()
        controller.defaults = defaults
        controller.onDrillIn = { _ in }
        controller.autosaveName = "pinned"
        return controller
    }

    func updateNSViewController(_ controller: DataGridController, context: Context) {
        controller.apply(data)
        controller.select(selection)
        controller.clicked(row: 1, column: 1, in: controller.tableView)
    }
}

@MainActor
@Test("the pinned table isn't tiled while nothing is pinned, so it never gets a negative width")
func emptyPinnedTableKeepsItsGeometry() {
    // QA re-check: every collection opened logged "Invalid view geometry: width is negative" from reloading the
    // hidden pinned table, which has no columns.
    let controller = makeController()
    controller.onDrillIn = { _ in }  // reloads the tables
    controller.apply(sampleData(revision: 2))
    #expect(controller.pinnedTableView.tableColumns.isEmpty)
    #expect(controller.pinnedTableView.frame.width >= 0)
    #expect(controller.tableView.numberOfRows == sampleData().rows.count)
}

@MainActor
@Test("pinning or hiding a column keeps the selected rows selected, without reporting a change")
func pinningKeepsTheSelection() {
    let controller = makeController()
    controller.select([1])
    var reported: [IndexSet] = []
    controller.onSelectionChange = { reported.append($0) }
    controller.setPinned(true, column: "age")
    #expect(controller.pinnedTableView.numberOfRows == controller.tableView.numberOfRows)
    #expect(controller.pinnedTableView.selectedRowIndexes == [1] && controller.tableView.selectedRowIndexes == [1])
    controller.hideColumn("name")
    controller.setPinned(false, column: "age")
    #expect(controller.tableView.selectedRowIndexes == [1] && reported.isEmpty)
}
