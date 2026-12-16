import BSONCore
import BisonAXID
import BisonDomain
import BisonFeatures
import BisonScript
import BisonTestSupport
import Foundation
import MCPAudit
import SnapshotTesting
import SuiteCore
import SuiteEditor
import SuiteKeychain
import SuiteStorage
import SuiteTestSupport
import SuiteUI
import SwiftUI
import Testing

@testable import BisonUI

private let local = ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017")

@MainActor
private func snapshot(
    _ view: some View, _ name: String, _ appearance: SnapshotAppearance = .light,
    size: CGSize = CGSize(width: 1000, height: 620), testName: String = #function
) {
    // A focused editor's blinking caret may differ between runs.
    assertHostedSnapshot(
        of: view, size: size, appearance: appearance, as: .image(precision: 0.995, perceptualPrecision: 0.98),
        named: "\(name)-\(appearance.rawValue)", testName: testName)
}

/// A builder on Local ▸ qa_shop ▸ orders, lists loaded.
@MainActor
private func builder(
    text: String = "", store: any SavedQueryStore = InMemorySavedQueries(), target: Bool = true
) async -> QueryBuilderModel {
    let workspace = WorkspaceModel(connections: [local], connector: InMemoryDatabaseConnector())
    let model = QueryBuilderModel(workspace: workspace, store: store, clock: TestClock(), abandonedRuns: { 0 })
    if target {
        model.target = QueryBuilderModel.Target(connectionID: local.id, database: "qa_shop", collection: "orders")
        await model.loadTargetLists()
    }
    model.text = text
    await model.reloadSavedQueries()
    return model
}

@MainActor
@Test(
    "the Query Builder before a query runs invites writing one", .tags(.snapshot), .spec("QRY-09"),
    arguments: SnapshotAppearance.allCases)
func queryBuilderIdle(appearance: SnapshotAppearance) async {
    let model = await builder(target: false)
    snapshot(QueryBuilderView(model: model), "idle", appearance)
}

@MainActor
@Test(
    "query results show as a table, and as JSON", .tags(.snapshot), .spec("QRY-09"),
    arguments: SnapshotAppearance.allCases)
func queryBuilderResults(appearance: SnapshotAppearance) async throws {
    let model = await builder(text: "db.orders.find({ status: 'paid' })\n  .sort({ _id: 1 })\n  .limit(5)")
    await model.runAndWait()
    #expect(model.resultDocuments.count == 5)
    let grid = DocumentGrid.build(from: model.resultDocuments, revision: model.revision)
    snapshot(QueryBuilderView(model: model, initialGrid: grid), "table", appearance)
    if appearance == .light {
        model.viewMode = .json
        let json = DocumentJSON.build(model.resultDocuments, canonical: false, revision: model.revision)
        snapshot(QueryBuilderView(model: model, initialJSON: json), "json", appearance)
        model.viewMode = .tree
        snapshot(QueryBuilderView(model: model), "tree", appearance)
    }
}

@MainActor
@Test("a count shows one big number; an invalid query points at the mistake", .tags(.snapshot), .spec("QRY-09"))
func queryBuilderCountAndError() async throws {
    let model = await builder(text: "db.orders.countDocuments({ status: 'paid' })")
    await model.runAndWait()
    guard case .loaded(.count) = model.result else {
        Issue.record("expected a count, got \(model.result)")
        return
    }
    snapshot(QueryBuilderView(model: model), "count")

    model.text = "db.orders.find({ status: 'paid' )"
    await model.runAndWait()
    #expect(model.error != nil)
    snapshot(QueryBuilderView(model: model), "invalid")

}

@MainActor
@Test("a script's console shows its output, each database call and errors", .tags(.snapshot), .spec("QRY-10"))
func queryBuilderConsole() async throws {
    let model = await builder(text: "")
    model.text = """
        const statuses = db.orders.distinct("status");
        for (const s of statuses) print(s.padEnd(10), db.orders.countDocuments({ status: s }));
        console.warn("done");
        db.orders.find({ status: "paid" }).limit(3)
        """
    await model.runAndWait()
    #expect(model.console.filter { $0.kind == .output }.count == 5)
    model.outputTab = .console
    snapshot(QueryBuilderView(model: model), "console")

    model.text = "print('before');\nundefinedFunction()"
    await model.runAndWait()
    #expect(model.error?.message.hasPrefix("Line 2:") == true)
    snapshot(QueryBuilderView(model: model), "scriptError")

    model.clearConsole()
    model.outputTab = .console
    snapshot(QueryBuilderView(model: model), "emptyConsole")
}

/// The builder at a height a test can change, as dragging the divider or resizing the window does.
@MainActor @Observable
private final class BuilderHeight {
    var value: CGFloat = 620
}

private struct ResizableBuilder: View {
    let model: QueryBuilderModel
    let height: BuilderHeight

    var body: some View { QueryBuilderView(model: model).frame(height: height.value) }
}

@MainActor
@Test(
    "a script taller than the editor's pane scrolls in it from its first line, clear of the bars around it",
    .spec("QRY-10"), .timeLimit(.minutes(3)), arguments: [NSScroller.Style.legacy, .overlay],
    [(30, false), (30, true), (60, false), (60, true)] as [(Int, Bool)])
func longScriptStaysInItsPane(style: NSScroller.Style, script input: (lineCount: Int, pasted: Bool)) async throws {
    let (lineCount, pasted) = input
    let lines = (0..<lineCount).map { "const value\($0) = \($0);" } + ["db.orders.find({ status: 'paid' }).limit(3)"]
    let script = lines.joined(separator: "\n")
    let model = await builder(text: pasted ? "db.orders.find({ status: 'paid' }).limit(3)" : script)
    await model.runAndWait()
    #expect(model.hasOutput)
    let height = BuilderHeight()
    let host = await hostView(ResizableBuilder(model: model, height: height), size: CGSize(width: 1000, height: 620))
    func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
    let views = descendants(host)
    let field = try #require(views.compactMap { $0 as? CodeFieldView }.first)
    let scrollView = try #require(field.textView.enclosingScrollView)
    scrollView.scrollerStyle = style
    await settle(host)
    if pasted {
        field.textView.selectAll(nil)
        field.textView.insertText(script, replacementRange: field.textView.selectedRange())
        await settle(host)
    } else {
        #expect(scrollView.contentView.bounds.minY == 0)  // text that was there when the editor opened
    }

    // The target bar's pickers above, the Console/Results tabs below.
    let tabs = views.filter { $0 is NSSegmentedControl }
    #expect(!tabs.isEmpty)
    /// What draws the text is the scroll view: the field's own frame was right while its scroll view, held at the
    /// text's height, ran off the field's top and took the first lines out of reach.
    func expectInPane(_ state: String) {
        let frame = scrollView.convert(scrollView.bounds, to: host)
        #expect(frame == field.convert(field.bounds, to: host), "\(state)")
        #expect(host.bounds.contains(frame), "\(state)")
        let pickers = popUps(in: host)
        #expect(pickers.count >= 3, "\(state)")
        for picker in pickers { #expect(!frame.intersects(picker.frame), "\(state): the editor covers \(picker)") }
        for bar in tabs {
            #expect(!frame.intersects(bar.convert(bar.bounds, to: host)), "\(state): it covers the tabs")
        }
        #expect(scrollView.documentView.map { $0.frame.height > scrollView.contentSize.height } == true, "\(state)")
    }
    expectInPane("as tall as the window")
    let fullHeight = field.frame.height
    height.value = 500
    await settle(host)
    #expect(field.frame.height < fullHeight)  // the pane really did shrink
    expectInPane("in a shorter pane")
    height.value = 620
    await settle(host)
    #expect(field.frame.height == fullHeight)
    expectInPane("back at full height")

    field.textView.scrollToEndOfDocument(nil)
    #expect(scrollView.contentView.bounds.minY > 0)
    field.textView.scrollToBeginningOfDocument(nil)
    await settle(host)
    #expect(scrollView.contentView.bounds.minY == 0)
}

// QA 2026-11-16 B2: at the minimum window width, with a saved query open, Run was squeezed to "R".
@MainActor
@Test(
    "at the window's minimum width the bar squeezes no control, however long the saved query's name",
    .spec("QRY-05", "QRY-09"), .timeLimit(.minutes(3)),
    arguments: ["Nothing", "Orders that failed in the last thirty days, grouped by customer and by region"])
func queryBuilderBarFitsTheMinimumWindow(name: String) async throws {
    let store = InMemorySavedQueries()
    let model = await builder(text: "db.orders.find({ status: 'nope' })", store: store)
    _ = try #require(await model.save(name: name, folder: "Checks", global: false))
    model.text += " "
    #expect(model.hasUnsavedChanges)
    let host = await hostView(
        QueryBuilderView(model: model), size: CGSize(width: MainWindowLayout.detailMinWidth, height: 560))
    let problems = controlsThatDontFit(in: host)
    #expect(problems.isEmpty, "\(problems.joined(separator: "; "))")
}

@MainActor
@Test("a pop-up offers the name chosen for it before its list has loaded")
func queryBuilderChoices() {
    #expect(QueryBuilderView.choices(["a", "b"], including: "b") == ["a", "b"])
    #expect(QueryBuilderView.choices([], including: "qa_shop") == ["qa_shop"])
    #expect(QueryBuilderView.choices(["a"], including: nil) == ["a"])
}

@MainActor
@Test("an open saved query offers Save changes; empty results say so", .tags(.snapshot), .spec("QRY-05"))
func queryBuilderSavedAndEmpty() async throws {
    let store = InMemorySavedQueries()
    let model = await builder(text: "db.orders.find({ status: 'nope' })", store: store)
    let saved = try #require(await model.save(name: "Nothing", folder: "Checks", global: false))
    model.text += " "
    #expect(model.current?.id == saved.id && model.hasUnsavedChanges)
    await model.runAndWait()
    #expect(model.resultDocuments.isEmpty)
    snapshot(QueryBuilderView(model: model), "savedEmpty")
}

@MainActor
@Test(
    "the save sheet asks for a name, folder and where it's available", .tags(.snapshot), .spec("QRY-05"),
    arguments: SnapshotAppearance.allCases)
func saveQuerySheet(appearance: SnapshotAppearance) {
    var saved: SaveDraft?
    var cancelled = false
    let sheet = SaveQuerySheet(
        draft: SaveDraft(name: "Paid orders", folder: "Reports", global: false), folders: ["Reports", "Ops"],
        canSaveForCollection: true, onSave: { saved = $0 }, onCancel: { cancelled = true })
    snapshot(sheet, "sheet", appearance, size: CGSize(width: 420, height: 260))
    sheet.onSave(SaveDraft(name: "x", folder: "", global: true))
    sheet.onCancel()
    #expect(saved?.global == true && cancelled)
}

/// The text fields someone can type in, in a hosted view.
@MainActor
private func editableFields(in view: NSView) -> [NSTextField] {
    view.subviews.flatMap { subview -> [NSTextField] in
        let field = (subview as? NSTextField).flatMap { $0.isEditable ? [$0] : nil } ?? []
        return field + editableFields(in: subview)
    }
}

extension NSTextField {
    fileprivate var placeholderText: String? { placeholderAttributedString?.string ?? placeholderString }
}

@MainActor
@Test("saved queries are grouped by folder, with an empty state", .tags(.snapshot), .spec("QRY-05"))
func savedQueriesList() async throws {
    // The list is a search field over the results. In heavily loaded parallel runs, rounded text fields were laid out
    // a point shorter now and then (as if for a 12 pt font, though drawn at 13 pt), moving everything under the field
    // and failing the picture. So the results are snapshotted as wide as in the popover, and the field is checked
    // for being there.
    let empty = await builder()
    #expect(empty.visibleSavedQueries.isEmpty)
    let emptyList = snapshotHost(
        SavedQueriesList(model: empty) { _ in }, size: CGSize(width: 340, height: 240), appearance: .light)
    #expect(editableFields(in: emptyList).map(\.placeholderText) == ["Search saved queries"])
    snapshot(
        SavedQueriesResults(model: empty) { _ in }.padding(12), "emptyState", size: CGSize(width: 340, height: 184))

    let store = InMemorySavedQueries()
    let orders = MongoNamespace(database: "qa_shop", collection: "orders")
    for (name, folder, global) in [("Paid", "Reports", false), ("Refunds", "Reports", false), ("All", nil, true)] {
        try await store.save(
            SavedQuery(
                name: name, folder: folder,
                scope: global ? .global : .collection(connectionID: local.id, namespace: orders), text: "{}"))
    }
    let model = await builder(store: store)
    #expect(model.visibleSavedQueries.count == 3)
    let groupedList = snapshotHost(
        SavedQueriesList(model: model) { _ in }, size: CGSize(width: 340, height: 360), appearance: .light)
    #expect(editableFields(in: groupedList).map(\.placeholderText) == ["Search saved queries"])
    snapshot(SavedQueriesResults(model: model) { _ in }.padding(12), "groups", size: CGSize(width: 340, height: 304))
}

@MainActor
@Test("picking a saved query over unsaved text shows the Replace dialog and replaces nothing yet", .spec("QRY-05"))
func replaceUnsavedDialog() async throws {
    let typed = "db.orders.find({ draft: true })"
    let model = await builder(text: typed)
    let paid = SavedQuery(name: "Paid", scope: .global, text: "{ status: 'paid' }")
    model.requestOpen(paid)
    #expect(model.pendingOpen == paid)
    // Hosting the builder presents the dialog; only the user's Replace opens the query.
    _ = snapshotHost(QueryBuilderView(model: model), size: CGSize(width: 1000, height: 620), appearance: .light)
    #expect(model.pendingOpen == paid && model.text == typed && model.current == nil)
    model.cancelPendingOpen()
    #expect(model.pendingOpen == nil && model.text == typed)
}

@MainActor
@Test("a results build that finishes after a newer run, or another view, is dropped", .spec("QRY-09"))
func staleResultsBuildDropped() async throws {
    let model = await builder(text: "db.orders.find({ status: 'paid' }).limit(3)")
    await model.runAndWait()
    #expect(model.resultDocuments.count == 3)

    for replace in [{ model.newQuery() }, { model.viewMode = .json }] {
        await model.runAndWait()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let stale = Task {
            await QueryBuilderView.presentation(of: model) { _, documents, revision in
                for await _ in gate { break }
                return .grid(DocumentGrid.build(from: documents, revision: revision))
            }
        }
        await Task.yield()
        replace()  // newer results, or another view, arrive while the older rows are built
        open.yield()
        let value = await stale.value
        #expect(value == nil)
        model.viewMode = .table
    }

    model.text = "db.orders.find({ status: 'paid' }).limit(3)"
    await model.runAndWait()
    guard case .grid(let grid)? = await QueryBuilderView.presentation(of: model) else {
        Issue.record("expected the current results as a grid")
        return
    }
    #expect(grid.rows.count == 3 && grid.revision == model.revision)
    model.viewMode = .json
    guard case .json? = await QueryBuilderView.presentation(of: model) else {
        Issue.record("expected the current results as JSON")
        return
    }
    model.viewMode = .tree
    #expect(await QueryBuilderView.presentation(of: model) == nil)
}

@MainActor
@Test("the result grid copies exact values and defuses formulas", .spec("DOC-06", "QRY-09"))
func resultGridCopiesExactValues() async throws {
    let workspace = WorkspaceModel(connections: [local], connector: InMemoryDatabaseConnector())
    await workspace.connect(local.id)
    let client = try #require(workspace.client(for: local.id))
    let tags: BSONValue = .array(BSONDocument(array: ["a", "b"]))
    _ = try await client.insert(
        [["_id": 1, "cell": "=HYPERLINK(\"http://x\")", "tags": tags, "big": .int64(9_007_199_254_740_993)]],
        into: MongoNamespace(database: "qa_shop", collection: "formulas"))
    let model = QueryBuilderModel(
        workspace: workspace, store: InMemorySavedQueries(), clock: TestClock(), abandonedRuns: { 0 })
    model.target = QueryBuilderModel.Target(connectionID: local.id, database: "qa_shop")
    model.text = "db.formulas.find()"
    await model.runAndWait()
    guard case .grid(let data)? = await QueryBuilderView.presentation(of: model) else {
        Issue.record("expected a grid")
        return
    }
    let controller = DataGridController()
    controller.apply(data)
    controller.view.frame = NSRect(x: 0, y: 0, width: 800, height: 200)
    controller.view.layoutSubtreeIfNeeded()
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("bison.tests.\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    controller.pasteboard = pasteboard
    controller.select([0])
    controller.copy(nil)
    // The array's elements rather than its "[2]" preview, the exact Int64, and a quote before the formula.
    #expect(
        pasteboard.string(forType: .string)
            == [
                "1", "'=HYPERLINK(\"http://x\")", ShellSyntax.render(tags, style: .compact),
                ShellSyntax.render(.int64(9_007_199_254_740_993), style: .compact),
            ].joined(separator: "\t"))
}

@MainActor
@Test(
    "the sidebar starts with the Query Builder row", .tags(.snapshot), .spec("QRY-09", "UI-02"),
    arguments: SnapshotAppearance.allCases)
func sidebarQueryBuilderRow(appearance: SnapshotAppearance) async {
    let workspace = WorkspaceModel(connections: [local], connector: InMemoryDatabaseConnector())
    workspace.selection = .queryBuilder
    snapshot(
        SidebarView(model: workspace, showsQueryBuilder: true), "row", appearance, size: CGSize(width: 280, height: 200)
    )
}

@MainActor
@Test("selecting the Query Builder shows it in the main window, titled", .spec("QRY-09"))
func mainWindowShowsQueryBuilder() async {
    let workspace = WorkspaceModel(connections: [local], connector: InMemoryDatabaseConnector())
    let model = QueryBuilderModel(workspace: workspace, store: InMemorySavedQueries())
    workspace.selection = .queryBuilder
    snapshot(MainWindow(model: workspace, queryBuilder: model), "builder")
}

/// A builder on a scripted connector (holds and failures), targeting qa_shop.orders.
@MainActor
private func scriptedBuilder(_ connector: ScriptedDatabaseConnector, agents: Bool = false) async -> QueryBuilderModel {
    let workspace = WorkspaceModel(connections: [local], connector: connector)
    let model = QueryBuilderModel(
        workspace: workspace, store: InMemorySavedQueries(), clock: TestClock(), abandonedRuns: { 0 })
    model.target = QueryBuilderModel.Target(connectionID: local.id, database: "qa_shop", collection: "orders")
    await model.loadTargetLists()
    model.text = "db.orders.find()"
    return model
}

@MainActor
@Test(
    "running shows progress with Cancel; failures explain themselves with Try Again", .tags(.snapshot),
    .spec("QRY-09"))
func queryBuilderRunningAndFailed() async throws {
    let connector = ScriptedDatabaseConnector()
    let model = await scriptedBuilder(connector)
    connector.holdNextFind()
    model.run()
    try await waitWhile { !connector.isHoldingFind }
    #expect(model.isRunning)
    snapshot(QueryBuilderView(model: model), "running")
    connector.releaseFind()
    try await waitWhile { model.isRunning }
    #expect(model.hasMore)  // 240 orders, first page only
    let grid = DocumentGrid.build(from: model.resultDocuments, revision: model.revision)
    snapshot(QueryBuilderView(model: model, initialGrid: grid), "showMore")

    connector.failFind(with: Problem(title: "Can't reach localhost", message: "Connection refused."))
    await model.runAndWait()
    #expect(model.result.problem?.title == "Can't reach localhost")
    snapshot(QueryBuilderView(model: model), "failed")
}

@MainActor
@Test("a save problem shows under the editor", .tags(.snapshot), .spec("QRY-05"))
func queryBuilderProblemAndSheet() async throws {
    let model = await scriptedBuilder(ScriptedDatabaseConnector())
    #expect(await model.save(name: "  ", folder: nil, global: true) == nil)
    #expect(model.problem != nil)
    snapshot(QueryBuilderView(model: model), "problem")
}

@MainActor
@Test("with agent access on, the builder's status bar shows the agents robot", .tags(.snapshot), .spec("MCP-42"))
func queryBuilderWithAgents() async throws {
    let workspace = WorkspaceModel(connections: [local], connector: ScriptedDatabaseConnector())
    let name = "bison.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name) ?? .standard
    defaults.removePersistentDomain(forName: name)
    let agents = AgentsHost(
        workspace: workspace,
        auditStore: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)),
        keychain: InMemoryKeychainClient(), defaults: defaults, presenter: DenyAllPresenter())
    agents.preferences.isEnabled = true
    await agents.apply()
    #expect(agents.serverURL != nil)
    let model = QueryBuilderModel(
        workspace: workspace, store: InMemorySavedQueries(), clock: TestClock(), abandonedRuns: { 0 })
    snapshot(QueryBuilderView(model: model).environment(agents), "agents", size: CGSize(width: 1000, height: 300))
    agents.preferences.isEnabled = false
    await agents.apply()
}

@MainActor
@Test("the console reads a warning or an error out as one, not only its text", .spec("QRY-10"), .timeLimit(.minutes(3)))
func consoleLinesReadTheirKind() async {
    let entries = [
        ConsoleEntry(id: 1, kind: .output, text: "42"), ConsoleEntry(id: 2, kind: .warning, text: "slow"),
        ConsoleEntry(id: 3, kind: .error, text: "orders is not defined"),
    ]
    let host = await hostView(
        VStack { ForEach(entries) { ConsoleLine(entry: $0, fontSize: .default) } },
        size: CGSize(width: 400, height: 120))
    for line in ["42", "Warning: slow", "Error: orders is not defined"] { #expect(shows(line, in: host), "\(line)") }
}
