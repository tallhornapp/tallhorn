import BSONCore
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

private let orders = MongoNamespace(database: "qa_shop", collection: "orders")
private let paidOrders = MongoNamespace(database: "qa_shop", collection: "paid_orders")

@MainActor
private func documents(
    _ connector: ScriptedDatabaseConnector = ScriptedDatabaseConnector(), _ namespace: MongoNamespace = orders,
    isView: Bool = false
) async throws -> DocumentsModel {
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(namespace: namespace, client: client, isView: isView, clock: TestClock())
    await model.run()
    return model
}

@MainActor
@Test("a view's documents can be read but not inserted, edited or deleted", .spec("EDT-04", "EDT-05"))
func viewsAreReadOnly() async throws {
    // QA F-M5-6: a view offered Insert and inline editing, and the server's refusal came back in its own words.
    let connector = ScriptedDatabaseConnector()
    let model = try await documents(connector, paidOrders, isView: true)
    model.insertDocument(fromTemplate: true)
    #expect(model.editor == nil)
    #expect(model.gate.problem?.title == "“paid_orders” is a view")
    model.gate.problem = nil
    let first = try #require(model.document(at: 0))
    #expect(!(await model.updateCell(rowID: try #require(DocumentsModel.rowID(of: first)), key: "status", text: "x")))
    #expect(model.gate.problem != nil)
    model.duplicate(row: 0)
    #expect(model.editor == nil)
    model.selection = [0]
    await model.deleteSelected()
    #expect(model.gate.pending == nil)
    #expect(connector.calls.writes.isEmpty)
    // Reading is fine: the document opens read-only.
    model.edit(row: 0, locked: true)
    #expect(model.editor?.isLocked == true)
}

@MainActor
@Test("the workspace opens a view's documents read-only once the catalog says it's a view", .spec("UI-02"))
func workspaceKnowsViews() async throws {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017")
    let workspace = WorkspaceModel(connections: [profile], connector: ScriptedDatabaseConnector())
    await workspace.connect(profile.id)
    await workspace.setExpanded(true, database: "qa_shop", connection: profile.id)
    workspace.selection = .collection(profile.id, database: "qa_shop", name: "paid_orders")
    let view = try #require(workspace.activeTab)
    #expect(workspace.documents(for: view)?.isView == true)
    workspace.selection = .collection(profile.id, database: "qa_shop", name: "orders")
    let collection = try #require(workspace.activeTab)
    #expect(workspace.documents(for: collection)?.isView == false)
}

@MainActor
@Test("a view opened before its database's collections are listed is read-only once they are", .spec("EDT-05"))
func viewFlagFollowsTheCatalog() async throws {
    // QA review Rm3: opened from Recents or a link, a view stayed editable for the model's life.
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017")
    let workspace = WorkspaceModel(connections: [profile], connector: ScriptedDatabaseConnector())
    await workspace.connect(profile.id)
    workspace.selection = .collection(profile.id, database: "qa_shop", name: "paid_orders")
    let tab = try #require(workspace.activeTab)
    let model = try #require(workspace.documents(for: tab))
    #expect(!model.isView)  // not listed yet
    await workspace.loadCollections(database: "qa_shop", connection: profile.id)
    #expect(model.isView)
}

@MainActor
@Test("Go to Page reads that page, and knows how many there are", .spec("DOC-04"))
func goToPage() async throws {
    // QA F-M5-3: only Previous and Next existed.
    let connector = ScriptedDatabaseConnector()
    let model = try await documents(connector)
    let total = connector.documents(in: orders).count
    #expect(model.pageCount == (total + 49) / 50)
    #expect(model.pageNumber == 1)
    await model.goToPage(3)
    #expect(model.pageNumber == 3)
    #expect(model.lastPage?.range?.lowerBound == 101)
    #expect(connector.calls.finds.last?.skip == 100)
    await model.goToPage(99)  // past the last page: nothing happens
    #expect(model.pageNumber == 3)
    await model.goToPage(0)
    #expect(model.pageNumber == 3)
    await model.nextPage()
    #expect(model.lastPage?.range?.lowerBound == 151)
    await model.previousPage()
    await model.previousPage()
    #expect(model.lastPage?.range?.lowerBound == 51)
    model.isChoosingPage = true
    await model.goToPage(1)
    #expect(!model.isChoosingPage && model.pageNumber == 1)

    // With a filter, the page count comes from a Count, once there is one.
    model.draft.filter = "{ status: 'paid' }"
    await model.run()
    #expect(model.pageCount == nil && model.lastPossiblePage == nil)
    // Without one, a page past the end comes back empty and the view stays where it was (QA review Rm4).
    await model.goToPage(1_000)
    #expect(model.pageNumber == 1 && model.lastPage?.documents.isEmpty == false)
    await model.count()
    #expect(model.pageCount != nil)

    // A limit bounds the pages even without a count.
    model.draft.filter = "{ status: 'new' }"
    model.draft.limit = "120"
    await model.run()
    #expect(model.pageCount == nil && model.lastPossiblePage == 3)
    let finds = connector.calls.finds.count
    await model.goToPage(4)
    #expect(connector.calls.finds.count == finds && model.pageNumber == 1)
}

@MainActor
@Test("the status bar's elapsed time starts with a query or Count and stops with it", .spec("DOC-09", "DOC-05"))
func elapsedTimeStarts() async throws {
    // QA F-M5-10: nothing said how long a long query had been running.
    let connector = ScriptedDatabaseConnector()
    let model = try await documents(connector)
    #expect(model.queryStartedAt == nil)
    connector.holdNextFind()
    let run = Task { await model.run() }
    try await waitWhile { !connector.isHoldingFind }
    #expect(model.queryStartedAt != nil)
    connector.releaseFind()
    await run.value
    #expect(model.queryStartedAt == nil)

    model.draft.filter = "{ status: 'paid' }"
    await model.run()
    connector.holdNextCount()
    let count = Task { await model.count() }
    try await waitWhile { !connector.isHoldingCount }
    #expect(model.countStartedAt != nil)
    model.cancelCount()
    #expect(model.countStartedAt == nil)
    connector.releaseCount()
    await count.value
}

@MainActor
@Test("the query bar knows when its text isn't what the results came from", .spec("QRY-01"))
func unrunChanges() async throws {
    // QA F-M4-5: an edited filter sat above the previous query's results with no hint.
    let model = try await documents()
    #expect(!model.hasUnrunChanges)
    model.draft.filter = "{ status: 'paid' }"
    #expect(model.hasUnrunChanges)
    await model.run()
    #expect(!model.hasUnrunChanges)
    model.draft.filter = "{ status: "
    #expect(model.hasUnrunChanges)  // text that doesn't parse isn't what's on screen either
    model.draft.filter = "{ status: 'paid' }"
    #expect(!model.hasUnrunChanges)
}

@MainActor
@Test(
    "Settings ▸ General reaches open collections: the time limit at once, the page size at the next Run",
    .spec("DOC-04"))
func openCollectionsFollowSettings() async throws {
    // QA F-M5-8: only views opened after a change followed it.
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017")
    let connector = ScriptedDatabaseConnector()
    let workspace = WorkspaceModel(connections: [profile], connector: connector)
    var defaults = QueryDefaults(pageSize: 50, timeLimitSeconds: 60)
    workspace.queryDefaults = { defaults }
    await workspace.connect(profile.id)
    workspace.selection = .collection(profile.id, database: "qa_shop", name: "orders")
    let tab = try #require(workspace.activeTab)
    let model = try #require(workspace.documents(for: tab))
    await model.run()
    let aggregation = try #require(workspace.aggregation(for: tab))
    #expect(model.maxTimeMS == 60_000 && aggregation.maxTimeMS == 60_000)

    defaults = QueryDefaults(pageSize: 100, timeLimitSeconds: 10)
    workspace.applyQueryDefaults()
    #expect(model.maxTimeMS == 10_000 && aggregation.maxTimeMS == 10_000)
    #expect(model.pageSize == 50)  // the page on screen keeps its paging
    await model.nextPage()
    #expect(model.pageSize == 50 && connector.calls.finds.last?.maxTimeMS == 10_000)
    await model.run()
    #expect(model.pageSize == 100 && model.lastPage?.documents.count == 100)
    #expect(connector.calls.estimateTimeLimits.last == 10_000)  // QA F-M7-6: the estimate too

    // The user's own choice wins over a later default.
    defaults = QueryDefaults(pageSize: 20, timeLimitSeconds: 10)
    workspace.applyQueryDefaults()
    await model.setPageSize(500)
    await model.run()
    #expect(model.pageSize == 500)
    // Any other preferences write (a column's width) posts the same notification: the choice still stands (QA review
    // R3).
    workspace.applyQueryDefaults()
    await model.run()
    #expect(model.pageSize == 500)
}

@MainActor
@Test(
    "collections opened with saved defaults keep the user's page size through unrelated preference writes",
    .spec("DOC-04"))
func savedDefaultsAreTheBaseline() async throws {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017")
    let workspace = WorkspaceModel(connections: [profile], connector: ScriptedDatabaseConnector())
    workspace.queryDefaults = { QueryDefaults(pageSize: 100, timeLimitSeconds: 30) }
    workspace.applyQueryDefaults()  // nothing open: nothing to follow
    await workspace.connect(profile.id)
    workspace.selection = .collection(profile.id, database: "qa_shop", name: "orders")
    let model = try #require(workspace.activeTab.flatMap { workspace.documents(for: $0) })
    #expect(model.pageSize == 100 && model.maxTimeMS == 30_000)
    await model.setPageSize(20)
    workspace.applyQueryDefaults()  // the same saved values: nothing changed
    await model.run()
    #expect(model.pageSize == 20)
}

@MainActor
@Test("quitting closes every editor through its model", .spec("EDT-01"))
func discardEditorsForQuit() async throws {
    // QA F-M7-5 re-check: with only the sheet windows ended, SwiftUI kept the editors presented and cancelled the quit.
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017")
    let workspace = WorkspaceModel(connections: [profile], connector: ScriptedDatabaseConnector())
    await workspace.connect(profile.id)
    workspace.selection = .collection(profile.id, database: "qa_shop", name: "orders")
    let documents = try #require(workspace.activeTab.flatMap { workspace.documents(for: $0) })
    documents.insertDocument()
    workspace.beginNewConnection()
    #expect(documents.editor != nil && workspace.editor != nil && workspace.hasUnsavedEditorWork)
    workspace.discardEditorsForQuit()
    #expect(documents.editor == nil && workspace.editor == nil && !workspace.hasUnsavedEditorWork)
}

// QA F-M7-5: Quit said nothing about unsaved work.
@MainActor
@Test("Quit asks first only while an open editor holds unsaved work", .spec("EDT-01", "CONN-01"))
func unsavedEditorWork() async throws {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017")
    let workspace = WorkspaceModel(connections: [profile], connector: ScriptedDatabaseConnector())
    #expect(!workspace.hasUnsavedEditorWork)
    workspace.beginNewConnection()
    #expect(!workspace.hasUnsavedEditorWork)  // a blank form
    workspace.editor?.uriText = "mongodb://h"
    #expect(workspace.hasUnsavedEditorWork)
    workspace.editor = nil
    await workspace.connect(profile.id)
    workspace.selection = .collection(profile.id, database: "qa_shop", name: "orders")
    let model = try #require(workspace.activeTab.flatMap { workspace.documents(for: $0) })
    await model.run()
    model.edit(row: 0)
    #expect(!workspace.hasUnsavedEditorWork)  // opened, nothing changed
    model.insertDocument()
    #expect(workspace.hasUnsavedEditorWork)
}

// QA F-M6-3: only completed queries were recorded, though a failed one is the one worth fixing.
@MainActor
@Test("history keeps a query that failed or was cancelled, without a count", .spec("QRY-04"), .timeLimit(.minutes(3)))
func unfinishedRunsInHistory() async throws {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017")
    let connector = ScriptedDatabaseConnector()
    let history = InMemoryQueryHistory()
    let workspace = WorkspaceModel(connections: [profile], connector: connector, history: history)
    await workspace.connect(profile.id)
    workspace.selection = .collection(profile.id, database: "qa_shop", name: "orders")
    let model = try #require(workspace.activeTab.flatMap { workspace.documents(for: $0) })
    await model.run()
    connector.failFind(with: Problem(title: "Operation exceeded time limit", message: "x"))
    model.draft.filter = "{ status: 'slow' }"
    await model.run()
    connector.failFind(with: nil)
    connector.holdNextFind()
    model.draft.filter = "{ status: 'stopped' }"
    let run = Task { await model.run() }
    try await waitWhile { !connector.isHoldingFind }
    model.cancel()
    connector.releaseFind()
    await run.value
    try await waitWhile { history.all.count < 3 }
    let recorded = Dictionary(history.all.map { ($0.filter, $0.resultCount) }, uniquingKeysWith: { first, _ in first })
    #expect(recorded[""] == .some(50))
    #expect(recorded["{ status: 'slow' }"] == .some(nil) && recorded["{ status: 'stopped' }"] == .some(nil))
}

// QA F-M6-1: the error didn't say where it was, and outlived the text it was about.
@MainActor
@Test("a query error says where it is, and goes when its text changes", .spec("QRY-01"))
func queryErrorsSayWhere() async throws {
    let model = try await documents()
    model.draft.filter = "{ _id: ObjectId('zz') }"
    await model.run()
    let error = try #require(model.fieldErrors.first)
    #expect(model.errorDescription(error) == "Filter, column \(error.range.lowerBound + 1): \(error.message)")
    model.draft.sort = "{ a: 1 }"  // another field: the filter's error stays
    #expect(model.fieldErrors.count == 1)
    model.draft.filter = ""
    #expect(model.fieldErrors.isEmpty)
    model.draft.filter = "{\n  a: /x\n}"
    await model.run()
    let multiline = try #require(model.fieldErrors.first)
    #expect(model.errorDescription(multiline).hasPrefix("Filter, line 2, column "))
}

// QA F-M10-1: the export applied the query's filter without a word, and the whole collection couldn't be chosen.
@MainActor
@Test("the export shows the query it applies, and can export the whole collection instead", .spec("IO-01"))
func exportScope() async throws {
    let model = try await documents()
    model.draft.filter = "{ status: 'paid' }"
    model.draft.sort = "{ total: -1 }"
    model.draft.limit = "100"
    await model.run()
    let export = model.makeExport()
    #expect(export.currentQueryText == #"{ status: "paid" } · sort { total: -1 } · limit 100"#)
    #expect(!export.exportsWholeCollection)
    export.exportsWholeCollection = true
    #expect(export.options.source == .collection && export.availableColumns == .idle)
    export.exportsWholeCollection = false
    guard case .query(let query) = export.options.source else {
        Issue.record("the query wasn't restored")
        return
    }
    #expect(query.limit == 100)
    // Without a query there's nothing to choose.
    let plain = try await documents().makeExport()
    #expect(plain.currentQueryText == nil)
    plain.exportsWholeCollection = false
    #expect(plain.options.source == .collection)
}

// QA F-M10-3: disconnecting mid-export closed the sheet and stopped it without a word.
@MainActor
@Test("disconnecting stops a running export, saves nothing and says so", .spec("IO-01"), .timeLimit(.minutes(3)))
func disconnectStopsExport() async throws {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017")
    let connector = ScriptedDatabaseConnector()
    let workspace = WorkspaceModel(connections: [profile], connector: connector)
    await workspace.connect(profile.id)
    workspace.selection = .collection(profile.id, database: "qa_shop", name: "orders")
    let model = try #require(workspace.activeTab.flatMap { workspace.documents(for: $0) })
    await model.run()
    model.beginExport()
    let export = try #require(model.presentedExport)
    export.options.format = .ndjson
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString).ndjson")
    connector.holdNextStream(afterBatches: 1)
    export.start(to: url)
    try await waitWhile { !connector.isHoldingStream }
    await workspace.disconnect(profile.id)
    #expect(workspace.problem?.title == "The export of “orders” stopped")
    #expect(workspace.problem?.message == "“Local” was disconnected while it ran, so nothing was saved.")
    await export.waitUntilFinished()
    #expect(export.state == .cancelled && !FileManager.default.fileExists(atPath: url.path))
}

@MainActor
@Test("a Count replaced by a newer one says nothing over it", .spec("DOC-05"), .timeLimit(.minutes(3)))
func replacedCountStaysQuiet() async throws {
    // QA review: the cancelled Count's "idle" landed over the newer Count's progress.
    let connector = ScriptedDatabaseConnector()
    let model = try await documents(connector)
    model.draft.filter = "{ status: 'paid' }"
    await model.run()
    connector.holdNextCount()
    let first = Task { await model.count() }
    try await waitWhile { !connector.isHoldingCount }
    connector.holdNextCount()
    let second = Task { await model.count() }
    await first.value
    #expect(model.matchCount.isLoading)  // still the second one's
    try await waitWhile { !connector.isHoldingCount }
    connector.releaseCount()
    await second.value
    #expect(model.matchCount.value != nil)
}
