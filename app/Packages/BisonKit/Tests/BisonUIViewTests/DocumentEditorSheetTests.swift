import AppKit
import BSONCore
import BisonAXID
import BisonDomain
import BisonFeatures
import BisonTestSupport
import SnapshotTesting
import SuiteCore
import SuiteDesign
import SuiteTestSupport
import SwiftUI
import Testing

@testable import BisonUI

private let ns = MongoNamespace(database: "qa_shop", collection: "orders")

private let person: BSONDocument = [
    "_id": 1, "name": "Ann", "price": 15.0, "at": .date(1_727_526_300_123), "plan": "pro",
]

@MainActor
private func editing(
    _ document: BSONDocument = person, projection: String = "",
    connection: ConnectionSafetyFlags = ConnectionSafetyFlags()
) async throws -> (DocumentsModel, DocumentEditorModel, ScriptedDatabaseConnector) {
    let connector = ScriptedDatabaseConnector(documents: [ns: [document]])
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(
        namespace: ns, client: client, draft: QueryDraft(projection: projection), connection: connection,
        clock: TestClock())
    await model.run()
    model.edit(row: 0)
    return (model, try #require(model.editor), connector)
}

@MainActor
private func host(_ editor: DocumentEditorModel, size: CGSize = CGSize(width: 760, height: 620)) -> NSView {
    snapshotHost(DocumentEditorSheet(editor: editor, onClose: {}), size: size, appearance: .light)
}

/// Lets SwiftUI apply pending updates, without waiting on the clock.
@MainActor
private func render(_ host: NSView) {
    host.needsLayout = true
    host.layoutSubtreeIfNeeded()
    host.displayIfNeeded()
}

@MainActor
private func snapshot(
    _ view: some View, _ name: String, size: CGSize, appearance: SnapshotAppearance = .light,
    testName: String = #function
) {
    assertHostedSnapshot(
        of: view, size: size, appearance: appearance, as: .image(precision: 0.99, perceptualPrecision: 0.98),
        named: "\(name).\(appearance.rawValue)", testName: testName)
}

extension NSView {
    fileprivate func descendants<T: NSView>(of type: T.Type) -> [T] {
        subviews.flatMap { ($0 as? T).map { [$0] } ?? [] + $0.descendants(of: type) }
    }
}

/// Types into a hosted text field the way the keyboard does: through its field editor.
@MainActor
private func type(_ text: String, into field: NSTextField, replacingAll: Bool = false) throws {
    if field.currentEditor() == nil { field.window?.makeFirstResponder(field) }
    let editor = try #require(field.currentEditor() as? NSTextView)
    if replacingAll { editor.selectAll(nil) }
    editor.insertText(text, replacementRange: editor.selectedRange())
}

@MainActor
private func field(showing text: String, in host: NSView) throws -> NSTextField {
    try #require(host.descendants(of: NSTextField.self).first { $0.isEditable && $0.stringValue == text })
}

// MARK: - Layout

@MainActor
@Test("Add Field sits inside the tree's box, inset like its rows, not on the box's edge", .spec("EDT-01"))
func addFieldIsInsetInTheTreeBox() async throws {
    let (_, editor, _) = try await editing()
    let view = host(editor)
    render(view)
    let tree = try #require(view.descendants(of: NSScrollView.self).first { $0.documentView is NSTableView })
    let box = tree.convert(tree.bounds, to: view)
    let button = try #require(hostedElement(AXID.Editor.addField, in: view)).frame
    #expect(box.contains(button), "\(button) outside \(box)")
    #expect(button.minX - box.minX >= Spacing.s, "the + touches the box's left edge")
    #expect(box.maxY - button.maxY >= Spacing.xs, "the label sits on the box's bottom edge")
}

@MainActor
@Test("the changes block hugs a short list and stops at its maximum for a long one, which scrolls", .spec("EDT-03"))
func changesBlockHugsItsContent() {
    func height(lines: Int) -> CGFloat {
        let block = CappedHeight(maximum: 110) {
            ScrollView {
                VStack(alignment: .leading) { ForEach(0..<lines, id: \.self) { Text(verbatim: "line \($0)") } }
            }
        }
        return NSHostingView(rootView: block.frame(width: 300)).fittingSize.height
    }
    #expect(height(lines: 1) < 40)
    #expect(height(lines: 2) > height(lines: 1))
    #expect(height(lines: 40) == 110)
}

@MainActor
@Test("one pending change shows in a block that fits it, under its heading", .spec("EDT-03"))
func oneChangeFitsItsBlock() async throws {
    let (_, editor, _) = try await editing()
    let name = try #require(editor.document.children(of: nil).first { editor.document.displayKey(of: $0) == "name" })
    try editor.document.setValue(.string("Bea"), for: name)
    let view = host(editor)
    render(view)
    let changes = try #require(hostedElement(AXID.Editor.changes, in: view))
    #expect(changes.label.hasPrefix("Saving writes 1 change"))
    #expect(changes.frame.height < 80, "a single change left \(changes.frame.height) pt of block")
}

// MARK: - Typing (EDT-01)

@MainActor
@Test("a value field keeps exactly what's typed: 20 over 15.0 stays \"20\" until Return", .spec("EDT-01"))
func valueFieldKeepsTypedText() async throws {
    let (_, editor, _) = try await editing()
    let view = host(editor)
    let price = try field(showing: "15.0", in: view)
    try type("2", into: price, replacingAll: true)
    render(view)
    #expect(price.stringValue == "2")  // not "2.0", which the next keystroke would turn into 2.00
    try type("0", into: price)
    render(view)
    #expect(price.stringValue == "20")
    #expect(editor.document.document["price"] == 15.0)  // nothing applied while typing

    let fieldEditor = try #require(price.currentEditor() as? NSTextView)
    fieldEditor.insertNewline(nil)  // Return
    render(view)
    #expect(editor.document.document["price"] == 20.0)
    #expect(price.stringValue == "20.0")
}

@MainActor
@Test("a date can be typed in full, and a bad one shows its error under the field", .spec("EDT-01", "EDT-08"))
func dateFieldTakesTypedDate() async throws {
    let (_, editor, _) = try await editing()
    editor.setTimeZone(.gmt)
    let view = host(editor)
    let at = try field(showing: "2024-09-28T12:25:00.123Z", in: view)
    try type("2026-09-28T14:05:00.123Z", into: at, replacingAll: true)
    render(view)
    #expect(at.stringValue == "2026-09-28T14:05:00.123Z")
    try #require(at.currentEditor() as? NSTextView).insertNewline(nil)
    #expect(editor.document.document["at"] == .date(1_790_604_300_123))

    try type("2026-13-01", into: at, replacingAll: true)
    try #require(at.currentEditor() as? NSTextView).insertNewline(nil)
    render(view)  // the field sends its text again as editing ends: the error must survive that
    #expect(at.stringValue == "2026-13-01")
    let id = try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == "at" })
    #expect(editor.document.issue(for: id) == .invalidDate)
}

@MainActor
@Test("a field name typed and committed with Return renames the field", .spec("EDT-01"))
func keyFieldRenamesOnReturn() async throws {
    let (_, editor, _) = try await editing()
    let view = host(editor)
    let plan = try field(showing: "plan", in: view)
    try type("tier", into: plan, replacingAll: true)
    render(view)
    #expect(plan.stringValue == "tier" && editor.document.document.keys.last == "plan")
    try #require(plan.currentEditor() as? NSTextView).insertNewline(nil)
    #expect(editor.document.document.keys.last == "tier")
}

// MARK: - Raw EJSON (EDT-02)

@MainActor
@Test("the raw Extended JSON editor never turns typed quotes or dashes into typographic ones", .spec("EDT-02"))
func rawEditorKeepsQuotesAndDashes() async throws {
    let (_, editor, _) = try await editing()
    #expect(editor.setRawMode(true))
    let view = host(editor)
    let text = try #require(view.descendants(of: NSTextView.self).first { $0.string == editor.rawText })
    #expect(!text.isAutomaticQuoteSubstitutionEnabled && !text.isAutomaticDashSubstitutionEnabled)
    #expect(!text.isAutomaticTextReplacementEnabled && !text.isAutomaticSpellingCorrectionEnabled)
    #expect(text.isEditable)
    text.insertText(#""a--b""#, replacementRange: NSRange(location: 0, length: 0))
    #expect(editor.rawText.hasPrefix(#""a--b""#))
}

@MainActor
@Test(
    "the raw Extended JSON is colored like the query bar, up to a size where coloring would slow typing",
    .spec("EDT-02"))
func rawEditorIsColored() async throws {
    let (_, editor, _) = try await editing()
    #expect(editor.setRawMode(true))
    let view = host(editor)
    let text = try #require(view.descendants(of: NSTextView.self).first { $0.string == editor.rawText })
    let storage = try #require(text.textStorage)
    let ann = (text.string as NSString).range(of: "\"Ann\"").location
    let color = storage.attribute(.foregroundColor, at: ann, effectiveRange: nil) as? NSColor
    #expect(color != nil && color != NSColor.labelColor)  // a string, not plain text
    #expect(!QueryBar.highlightUpToLimit(#"{ "a": 1 }"#).isEmpty)
    let huge = "[" + String(repeating: "1,", count: QueryBar.highlightLimit / 2) + "1]"
    #expect(QueryBar.highlightUpToLimit(huge).isEmpty)
}

@MainActor
@Test("a locked document's raw Extended JSON can be read but not edited", .spec("EDT-02"))
func lockedRawEditorIsReadOnly() async throws {
    let (model, _, _) = try await editing()
    model.edit(row: 0, locked: true)
    let editor = try #require(model.editor)
    #expect(editor.setRawMode(true))
    let view = host(editor)
    let text = try #require(view.descendants(of: NSTextView.self).first { $0.string == editor.rawText })
    #expect(!text.isEditable && text.isSelectable)
    editor.unlock()
    render(view)
    #expect(text.isEditable)
}

// MARK: - Confirmation on top of the editor (CONN-08)

@MainActor
@Test(
    "on production the editor asks to confirm on top of itself; the documents view never asks behind it",
    .spec("CONN-08", "EDT-05"))
func confirmationBelongsToTheEditor() async throws {
    let (model, editor, connector) = try await editing(connection: ConnectionSafetyFlags(environment: .production))
    let view = host(editor)
    let name = try field(showing: "Ann", in: view)
    try type("Bea", into: name, replacingAll: true)
    #expect(!(await editor.save()))  // Save while still typing: the name is applied, then held for confirmation
    render(view)
    let pending = try #require(editor.gate.pending)
    #expect(pending.summary.confirmVerb == "Update" && connector.calls.writes.isEmpty)
    #expect(DocumentsView.pendingWrite(of: model) == nil)

    model.editor = nil  // Cancel: the confirmation goes with the editor, so nothing is written later
    #expect(model.gate.pending == nil && DocumentsView.pendingWrite(of: model) == nil)
    #expect(connector.calls.writes.isEmpty)

    // Without an editor, the documents view asks (a delete from the grid).
    model.selection = [0]
    await model.deleteSelected()
    #expect(DocumentsView.pendingWrite(of: model)?.id == model.gate.pending?.id)
    #expect(DocumentsView.pendingWrite(of: model)?.summary.confirmVerb == "Delete")
}

// MARK: - Time zone (EDT-08)

@MainActor
@Test("the time-zone choice switches between local time and UTC", .spec("EDT-08"))
func timeZoneChoice() async throws {
    let (_, editor, _) = try await editing()
    let berlin = try #require(TimeZone(identifier: "Europe/Berlin"))
    editor.setTimeZone(berlin)
    #expect(!editor.usesUTCBinding.wrappedValue)
    editor.usesUTCBinding.wrappedValue = true
    #expect(editor.timeZone == .gmt && editor.usesUTCBinding.wrappedValue)
    editor.usesUTCBinding.wrappedValue = false
    #expect(editor.timeZone == .current)
}

// MARK: - States (snapshots)

@MainActor
@Test(
    "a reorder warns that saving replaces the whole document", .tags(.snapshot), .spec("EDT-03"),
    arguments: SnapshotAppearance.allCases)
func replaceWarningSnapshot(appearance: SnapshotAppearance) async throws {
    let (_, editor, _) = try await editing()
    editor.setTimeZone(.gmt)
    let name = try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == "name" })
    let moved = try editor.document.moveDown(name)
    #expect(moved)
    snapshot(
        DocumentEditorSheet(editor: editor, onClose: {}), "replace", size: CGSize(width: 760, height: 620),
        appearance: appearance)
}

@MainActor
@Test(
    "a replace too large to check every field says only the changed fields are checked", .tags(.snapshot),
    .spec("EDT-03"))
func largeReplaceNoteSnapshot() throws {
    let original: BSONDocument = ["_id": 1, "a": 1, "b": 2]
    let update = try #require(try DocumentDiff.update(from: original, to: ["_id": 1, "b": 2, "a": 1]))
    snapshot(DiffList(update: update, checksOnlyChangedFields: true), "note", size: CGSize(width: 720, height: 150))
}

@MainActor
@Test(
    "an agent's document is read-only with an Unlock button", .tags(.snapshot), .spec("EDT-01"),
    arguments: SnapshotAppearance.allCases)
func lockedEditorSnapshot(appearance: SnapshotAppearance) async throws {
    let connector = ScriptedDatabaseConnector(documents: [ns: [person]])
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(namespace: ns, client: client, clock: TestClock())
    await model.run()
    model.edit(row: 0, locked: true)
    let editor = try #require(model.editor)
    editor.setTimeZone(.gmt)
    snapshot(
        DocumentEditorSheet(editor: editor, onClose: {}), "locked", size: CGSize(width: 760, height: 600),
        appearance: appearance)
}

@MainActor
@Test("a projected row's editor reads the whole document when shown", .spec("EDT-01"))
func projectedEditorLoadsWhenShown() async throws {
    let (_, editor, _) = try await editing(projection: "{ name: 1 }")
    #expect(editor.loading == .loading)
    _ = host(editor)  // the sheet's task reads the document
    var turns = 0
    while editor.loading == .loading, turns < 1_000 {
        await Task.yield()
        turns += 1
    }
    #expect(editor.loading == .loaded && editor.document.document == person)
}

@MainActor
@Test(
    "a projected row's editor says when the document is gone, or that it couldn't be read", .tags(.snapshot),
    .spec("EDT-01"), arguments: SnapshotAppearance.allCases)
func projectedEditorUnavailableSnapshots(appearance: SnapshotAppearance) async throws {
    let (_, gone, connector) = try await editing(projection: "{ name: 1 }")
    connector.setDocuments([ns: []])
    await gone.loadIfNeeded()
    snapshot(
        DocumentEditorSheet(editor: gone, onClose: {}), "gone", size: CGSize(width: 760, height: 560),
        appearance: appearance)

    let (_, failed, failing) = try await editing(projection: "{ name: 1 }")
    failing.failFind(with: Problem(title: "Not authorized", message: "find denied"))
    await failed.loadIfNeeded()
    snapshot(
        DocumentEditorSheet(editor: failed, onClose: {}), "failed", size: CGSize(width: 760, height: 560),
        appearance: appearance)
}

@MainActor
@Test(
    "a value that doesn't validate shows its error under the row", .tags(.snapshot), .spec("EDT-01"),
    arguments: SnapshotAppearance.allCases)
func invalidValueSnapshot(appearance: SnapshotAppearance) async throws {
    let (_, editor, _) = try await editing()
    editor.setTimeZone(.gmt)
    let price = try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == "price" })
    editor.setPendingText("twenty", for: price)
    editor.commitText(for: price)
    snapshot(
        DocumentEditorSheet(editor: editor, onClose: {}), "invalid", size: CGSize(width: 760, height: 600),
        appearance: appearance)
}

@MainActor
@Test(
    "the date picker shows the date in the chosen zone, in UTC and in local time", .tags(.snapshot), .spec("EDT-08"),
    arguments: SnapshotAppearance.allCases)
func datePickerSnapshot(appearance: SnapshotAppearance) async throws {
    let (_, editor, _) = try await editing()
    editor.setTimeZone(.gmt)
    let at = try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == "at" })
    let berlin = try #require(TimeZone(identifier: "Europe/Berlin"))
    snapshot(
        DatePickerPanel(editor: editor, id: at).environment(\.timeZone, berlin), "datePicker",
        size: CGSize(width: 560, height: 400), appearance: appearance)
}
