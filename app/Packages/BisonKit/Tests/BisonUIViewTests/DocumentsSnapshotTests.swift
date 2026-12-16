import AppKit
import BSONCore
import BisonDomain
import BisonDriver
import BisonFeatures
import BisonTestSupport
import SnapshotTesting
import SuiteCore
import SuiteDesign
import SuiteTestSupport
import SuiteUI
import SwiftUI
import Testing

@testable import BisonUI

private let ns = MongoNamespace(database: "qa_shop", collection: "orders")

@MainActor
private func model(_ connector: ScriptedDatabaseConnector = ScriptedDatabaseConnector(), namespace: MongoNamespace = ns)
    async throws -> DocumentsModel
{
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(namespace: namespace, client: client, clock: TestClock())
    await model.reload()
    return model
}

/// NSTableView draws its header's trailing corner slightly differently under `swift test` and xcodebuild
/// hosts, so grid snapshots tolerate ≤1% differing pixels. Content changes still fail.
@MainActor
private func snapshot(_ view: some View, _ name: String, _ appearance: SnapshotAppearance, testName: String = #function)
{
    assertHostedSnapshot(
        of: view, size: CGSize(width: 820, height: 360), appearance: appearance,
        as: .image(precision: 0.99, perceptualPrecision: 0.98), named: "\(name)-\(appearance.rawValue)",
        testName: testName)
}

@Test("columns are the union of keys with _id first; numeric columns are detected", .spec("DOC-01"))
func gridColumns() {
    let docs: [BSONDocument] = [["b": 1, "_id": 1, "s": "x"], ["b": 2.5, "c": .document([:]), "s": 3]]
    let grid = DocumentGrid.build(from: docs, revision: 7)
    #expect(grid.revision == 7)
    #expect(grid.columns.map(\.id) == ["_id", "b", "s", "c"])
    #expect(grid.columns.map(\.isNumeric) == [true, true, false, false])
    #expect(grid.rows[0][3] == nil)  // missing "c"
    #expect(grid.rows[1][0] == nil)  // missing "_id"
    #expect(grid.rows[1][3]?.text == "{}")
}

@Test("every BSON type maps to a value kind for coloring")
func kinds() throws {
    let id = try #require(ObjectId(hex: "650000000000000000000001"))
    let cases: [(BSONValue, ValueKind)] = [
        (.string("s"), .string), (.symbol("s"), .string), (.regex(BSONRegex(pattern: "a", options: "")), .string),
        (.double(1), .number), (.int32(1), .number), (.int64(1), .number),
        (.decimal128(try #require(Decimal128("1"))), .number), (.date(0), .date),
        (.timestamp(BSONTimestamp(t: 1, i: 1)), .date), (.objectId(id), .identifier),
        (.dbPointer(namespace: "a.b", id: id), .identifier), (.bool(true), .boolean), (.null, .null),
        (.undefined, .null), (.binary(BSONBinary(subtype: 0, data: [])), .binary), (.document([:]), .object),
        (.codeWithScope(code: "", scope: [:]), .object), (.array(BSONDocument(array: [])), .array),
        (.code("f"), .other), (.minKey, .other), (.maxKey, .other),
    ]
    for (value, kind) in cases { #expect(DocumentGrid.kind(of: value) == kind, "\(value.typeName)") }
    #expect(DocumentGrid.cell(.int32(5)).accessibilityLabel == "5, int")
}

@Test("very wide documents are capped at the column limit")
func columnCap() throws {
    let wide = try BSONDocument((0..<(DocumentGrid.maxColumns + 20)).map { ("f\($0)", BSONValue.int32(Int32($0))) })
    #expect(DocumentGrid.build(from: [wide], revision: 1).columns.count == DocumentGrid.maxColumns)
}

@MainActor
@Test(
    "a page of documents in the grid with the status bar", .tags(.snapshot), .spec("DOC-01", "UI-06"),
    arguments: SnapshotAppearance.allCases)
func loadedDocuments(appearance: SnapshotAppearance) async throws {
    let documents = try await model()
    // The view builds its grid in a task; prebuild it so the snapshot doesn't race that task.
    let grid = DocumentGrid.build(from: documents.lastPage?.documents ?? [], revision: documents.revision)
    snapshot(DocumentsView(model: documents, initialGrid: grid), "loaded", appearance)
}

@MainActor
@Test("empty, failed and loading states", .tags(.snapshot), .spec("DOC-01"))
func documentStates() async throws {
    let empty = try await model(namespace: MongoNamespace(database: "qa_empty", collection: "nothing_here"))
    // The query bar and the status bar (with the agents' badge) stay; the content says the collection is empty.
    snapshot(DocumentsView(model: empty), "empty", .light)
    #expect(empty.isEmptyCollection)
    // A query filled in on an empty collection (by an agent, say) stays visible and can be run.
    empty.draft.filter = "{ status: 'new' }"
    #expect(empty.isEmptyCollection && empty.hasUnappliedChanges)
    snapshot(DocumentsView(model: empty), "emptyWithDraft", .light)
    // A filter that matches nothing keeps the query bar and status bar, with Clear Filter.
    empty.draft.filter = "{ status: 'none' }"
    await empty.run()
    #expect(!empty.isEmptyCollection)
    snapshot(DocumentsView(model: empty), "noMatches", .light)
    await empty.clearFilter()
    #expect(empty.draft.filter.isEmpty && empty.isEmptyCollection)

    let connector = ScriptedDatabaseConnector()
    connector.failFind(with: Problem(title: "Not authorized", message: "The user can't read this collection."))
    snapshot(DocumentsView(model: try await model(connector)), "failed", .light)

    let client = try await ScriptedDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    snapshot(DocumentsView(model: DocumentsModel(namespace: ns, client: client)), "loading", .light)
}

@Test("durations: < 1 ms, whole milliseconds, then localized seconds")
func durationFormat() {
    #expect(DocumentsView.format(.microseconds(300)) == "< 1 ms")
    #expect(DocumentsView.format(.milliseconds(18)) == "18 ms")
    #expect(DocumentsView.format(.seconds(2), locale: Locale(identifier: "en_US")) == "2.0 s")
    #expect(DocumentsView.format(.milliseconds(12_345), locale: Locale(identifier: "de_DE")) == "12,3 s")
}

@MainActor
@Test("the status bar reads the range, the estimate, the time and how pages advance")
func statusText() async throws {
    let documents = try await model()
    #expect(DocumentsView.statusText(for: documents) == "1–50 of ~240 · < 1 ms")
    documents.draft = QueryDraft(filter: "{ status: 'paid' }", sort: "{ _id: 1 }")
    await documents.run()
    #expect(DocumentsView.statusText(for: documents) == "1–48 · < 1 ms · by _id")

    let client = try await ScriptedDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let fresh = DocumentsModel(namespace: ns, client: client)
    #expect(DocumentsView.statusText(for: fresh).isEmpty)
    fresh.draft.filter = "{ a: 1 }"  // filled in before anything loaded
    #expect(DocumentsView.statusText(for: fresh) == "Not run yet")
}

@MainActor
@Test("a query filled in before anything loaded shows Not Run Yet and runs nothing", .tags(.snapshot), .spec("MCP-15"))
func awaitingRun() async throws {
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let documents = DocumentsModel(namespace: ns, client: client, clock: TestClock())
    documents.draft = QueryDraft(filter: "{ status: 'paid' }")
    snapshot(DocumentsView(model: documents), "awaitingRun", .light)
    await documents.loadIfNeeded()  // the view's task when it appears
    #expect(connector.calls.finds.isEmpty && documents.isAwaitingRun)
}

@MainActor
@Test("a query that fails over results keeps them and shows why", .tags(.snapshot), .spec("DOC-01"))
func failedOverResults() async throws {
    let connector = ScriptedDatabaseConnector()
    let documents = try await model(connector)
    let grid = DocumentGrid.build(from: documents.lastPage?.documents ?? [], revision: documents.revision)
    connector.failFind(with: Problem(title: "Unknown operator", message: "$foo isn't a query operator."))
    documents.draft.filter = "{ $foo: 1 }"
    await documents.run()
    #expect(documents.failedQueryProblem != nil)
    snapshot(DocumentsView(model: documents, initialGrid: grid), "failedOverResults", .light)
}

/// A value the test reads and changes on the main actor while a build waits.
@MainActor
private final class Current {
    var revision = 1
}

@MainActor
@Test("a rebuild that finishes after a newer page came in is dropped, and so is a cancelled one", .spec("DOC-04"))
func staleRebuildDropped() async {
    let current = Current()
    let (gate, open) = AsyncStream<Void>.makeStream()
    let stale = Task {
        await DocumentsView.build(whileCurrent: current.revision == 1) {
            for await _ in gate { break }
            return "page 1"
        }
    }
    await Task.yield()
    current.revision = 2  // the next page arrived while page 1's rows were being built
    open.yield()
    #expect(await stale.value == nil)
    let fresh = await DocumentsView.build(whileCurrent: current.revision == 2) { "page 2" }
    #expect(fresh == "page 2")

    let (never, _) = AsyncStream<Void>.makeStream()
    let cancelled = Task {
        await DocumentsView.build(whileCurrent: true) {
            for await _ in never { break }
            return "cancelled"
        }
    }
    cancelled.cancel()
    #expect(await cancelled.value == nil)
}

@MainActor
@Test("grid rows carry their document's identity; rows without an _id can't be edited", .spec("EDT-04", "DOC-06"))
func gridRowIdentity() throws {
    let id = try #require(ObjectId(hex: "650000000000000000000001"))
    let docs: [BSONDocument] = [
        ["_id": .objectId(id), "name": "Ann", "tags": .array(BSONDocument(array: ["a", "b"]))],
        ["name": "No id"],
    ]
    let grid = DocumentGrid.build(from: docs, revision: 1)
    #expect(grid.rowIDs == [DocumentsModel.rowID(of: docs[0]), nil])
    #expect(grid.rows[0][1]?.editText == "Ann" && grid.rows[1][1]?.editText == nil)
    #expect(grid.rows[1][1]?.text == "No id")
    // Copies are exact: the array's elements, not its "[2]" preview; plain strings need nothing extra.
    #expect(grid.rows[0][2]?.text == "[2]" && grid.rows[0][2]?.copyText == #"[ "a", "b" ]"#)
    #expect(grid.rows[0][1]?.copyText == nil)
    #expect(DocumentGrid.cell(.string(String(repeating: "x", count: 300))).copyText?.count == 300)
}

@MainActor
@Test("a cell's context menu copies its value in every format", .spec("DOC-06"))
func cellContextMenu() async throws {
    let documents = try await model()
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("bison.tests.\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    let row = DocumentsModel.rowID(of: try #require(documents.document(at: 1)))
    let cell = GridCellRef(row: 1, rowID: row, column: "status")
    let items = DocumentsView.cellMenu(for: cell, model: documents, pasteboard: pasteboard)
    #expect(items.map(\.title) == DocumentCopyFormat.allCases.map { "Copy Value as \($0.title)" })
    for (item, format) in zip(items, DocumentCopyFormat.allCases) {
        item.action([1])
        #expect(
            pasteboard.string(forType: .string) == documents.copyText(field: "status", ofRow: row, at: 1, as: format))
    }
    #expect(pasteboard.string(forType: .string) == "paid")  // TSV: the value itself
}

@MainActor
@Test("a nested value's chip drills into the tree at that field", .spec("DOC-01"))
func drillIntoTree() async throws {
    let documents = try await model()
    let page = try #require(documents.lastPage?.documents)
    let row = DocumentsModel.rowID(of: page[3])
    let path = DocumentsView.drillInPath(GridCellRef(row: 0, rowID: row, column: "items"), in: page)
    let index = try #require(page[3].keys.firstIndex(of: "items"))
    #expect(path == TreePath(["3", "\(index):items"]))  // found by identity, not the stale row index
    #expect(DocumentsView.drillInPath(GridCellRef(row: 5, column: "items"), in: page)?.components.first == "5")
    #expect(DocumentsView.drillInPath(GridCellRef(row: 0, column: "missing"), in: page) == nil)
    #expect(DocumentsView.drillInPath(GridCellRef(row: 99, column: "items"), in: page) == nil)

    let source = DocumentTreeSource(documents: page, revision: 1)
    let pathValue = try #require(path)
    #expect(source.value(at: pathValue) == page[3]["items"])
}

@MainActor
@Test("the tree keeps one source per page, so the outline doesn't reload on every pass", .spec("DOC-02"))
func treeSourceReused() async throws {
    let documents = try await model()
    let cache = TreeSourceCache()
    let page = try #require(documents.lastPage?.documents)
    let first = cache.source(for: documents, documents: page)
    #expect(cache.source(for: documents, documents: page) === first && cache.made == 1)
    await documents.nextPage()
    #expect(cache.source(for: documents, documents: page) !== first && cache.made == 2)
    let other = try await model()
    _ = cache.source(for: other, documents: page)  // another model, even with the same revision
    #expect(cache.made == 3)
}

@MainActor
@Test(
    "the grid's context menu edits, duplicates, copies in every format and deletes", .spec("DOC-06", "EDT-01", "EDT-05")
)
func gridContextMenu() async throws {
    let documents = try await model()
    let grid = DocumentGrid.build(from: documents.lastPage?.documents ?? [], revision: documents.revision)
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("bison.tests.\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }

    let one = DocumentsView.gridMenu(for: [0], of: grid, model: documents, pasteboard: pasteboard)
    #expect(Array(one.map(\.title).prefix(2)) == ["Edit Document…", "Duplicate Document…"])
    #expect(one.last?.title == "Delete Document…")
    #expect(one.count == 3 + DocumentCopyFormat.allCases.count + 2)
    #expect(one.last?.isDestructive == true)

    one[0].action([0])
    #expect(documents.editor?.isInsert == false)
    documents.editor = nil
    one[1].action([0])
    #expect(documents.editor?.isInsert == true)
    documents.editor = nil

    for (offset, format) in DocumentCopyFormat.allCases.enumerated() {
        one[3 + offset].action([0, 1])
        #expect(pasteboard.string(forType: .string) == documents.copyText(for: [0, 1], as: format))
    }

    let many = DocumentsView.gridMenu(for: [0, 1, 2], of: grid, model: documents, pasteboard: pasteboard)
    #expect(many.count == DocumentCopyFormat.allCases.count + 2)  // no edit or duplicate for several rows
    #expect(many.last?.title == "Delete 3 Documents…")
    many.last?.action([0, 1, 2])
    try await waitUntil { documents.gate.pending != nil }  // deleting asks first
    #expect(documents.gate.pending?.summary.isDestructive == true)
    #expect(documents.gate.pending?.summary.affectedCount == 3)
}

@MainActor
@Test(
    "a row menu acts on the documents the table showed, never on rows a newer page put there",
    .spec("DOC-01", "EDT-05"), .timeLimit(.minutes(3)))
func gridMenuActsOnTheDocumentsShown() async throws {
    let connector = ScriptedDatabaseConnector()
    let documents = try await model(connector)
    let shown = try #require(documents.lastPage?.documents)
    let grid = DocumentGrid.build(from: shown, revision: documents.revision)
    let menu = DocumentsView.gridMenu(for: [1], of: grid, model: documents)

    // The next page arrives while the menu is open (or before the table rebuilt): row 1 is another document now.
    await documents.nextPage()
    #expect(documents.document(at: 1)?["_id"] != shown[1]["_id"])
    menu.last?.action([1])  // Delete Document…
    try await waitUntil { documents.gate.problem != nil }
    #expect(documents.gate.pending == nil, "nothing to confirm: the document chosen isn't on the page")
    #expect(documents.gate.problem?.title == "The results changed")
    menu[0].action([1])  // Edit Document…
    #expect(documents.editor == nil)
    #expect(connector.calls.writes.isEmpty)

    // Back on the first page, the chosen document is found by its identity and is the one deleted.
    await documents.previousPage()
    menu.last?.action([1])
    try await waitUntil { documents.gate.pending != nil }
    let pending = try #require(documents.gate.pending)
    #expect(pending.summary.affectedCount == 1)
    let chosenID = try #require(shown[1]["_id"])
    #expect(pending.summary.operationText.contains(ShellSyntax.render(chosenID, style: .compact)))
    documents.gate.cancel()
}

@MainActor
@Test("the editor and confirmation sheets present over the documents; write problems show a banner", .tags(.snapshot))
func documentsSheetsAndBanner() async throws {
    let documents = try await model()
    let grid = DocumentGrid.build(from: documents.lastPage?.documents ?? [], revision: documents.revision)
    let size = CGSize(width: 820, height: 360)

    // SwiftUI doesn't attach sheets to an offscreen window, so this only builds the sheets' content; the sheets
    // themselves are snapshotted in EditingViewsTests.
    documents.edit(row: 0)
    let editor = try #require(documents.editor)
    _ = snapshotHost(DocumentsView(model: documents, initialGrid: grid), size: size, appearance: .light)
    #expect(documents.editor === editor && !editor.isInsert)
    documents.editor = nil

    documents.selection = [0]
    await documents.deleteSelected()
    _ = snapshotHost(DocumentsView(model: documents, initialGrid: grid), size: size, appearance: .light)
    #expect(documents.gate.pending?.summary.isDestructive == true)
    documents.gate.cancel()
    #expect(documents.gate.pending == nil)

    documents.gate.problem = Problem(title: "Couldn't update the document", message: "The server refused the write.")
    snapshot(DocumentsView(model: documents, initialGrid: grid), "writeProblem", .light)
}
