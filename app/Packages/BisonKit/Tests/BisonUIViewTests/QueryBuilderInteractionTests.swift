import AppKit
import BSONCore
import BisonAXID
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import SwiftUI
import Testing

@testable import BisonUI

private let local = ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017")
private let size = CGSize(width: 1000, height: 620)

/// A builder on Local ▸ qa_shop ▸ orders.
@MainActor
private func builder(
    _ connector: any DatabaseConnector = InMemoryDatabaseConnector(),
    store: any SavedQueryStore = InMemorySavedQueries()
) async -> QueryBuilderModel {
    let workspace = WorkspaceModel(connections: [local], connector: connector)
    let model = QueryBuilderModel(workspace: workspace, store: store, clock: TestClock(), abandonedRuns: { 0 })
    model.target = QueryBuilderModel.Target(connectionID: local.id, database: "qa_shop", collection: "orders")
    await model.loadTargetLists()
    await model.reloadSavedQueries()
    return model
}

@MainActor
@Test(
    "Save… names a new query in its sheet; Cancel there saves nothing",
    .spec("QRY-05"), .timeLimit(.minutes(3)))
func savingFromTheBuilder() async throws {
    let model = await builder()
    model.text = "db.orders.find({ status: 'paid' })"
    let view = await hostView(QueryBuilderView(model: model), size: size, appearance: .light)
    var before = openWindows()
    press(AXID.QueryBuilder.save, in: view)
    await settle(view)
    let sheet = try #require(presented(containing: AXID.QueryBuilder.saveName, since: before))
    // On a collection, it's saved for this collection unless the user says otherwise.
    #expect(hostedElement(AXID.QueryBuilder.confirmSave, in: sheet)?.isEnabled == false)
    typeText("Paid orders", into: AXID.QueryBuilder.saveName, in: sheet)
    await settle(sheet)
    press(AXID.QueryBuilder.confirmSave, in: sheet)
    try await waitUntil { model.current?.name == "Paid orders" }
    #expect(
        model.current?.scope
            == .collection(connectionID: local.id, namespace: MongoNamespace(database: "qa_shop", collection: "orders"))
    )

    model.newQuery()
    model.text = "db.orders.countDocuments({})"
    await settle(view)
    before = openWindows()
    press(AXID.QueryBuilder.save, in: view)
    await settle(view)
    let second = try #require(presented(containing: AXID.QueryBuilder.saveName, since: before))
    press(label: "Cancel", in: second)
    await settle(view)
    #expect(model.savedQueries.count == 1 && model.current == nil)
}

@MainActor
@Test(
    "a script's write is confirmed in a sheet over the builder, and Cancel stops the script", .spec("QRY-10"),
    .timeLimit(.minutes(3)))
func scriptWriteConfirmation() async throws {
    let model = await builder()
    let first = "inserted_\(UUID().uuidString.prefix(8))"
    let second = "archived_\(UUID().uuidString.prefix(8))"
    model.text =
        "db.\(first).insertOne({ n: 1 });\nprint('inserted');\ndb.\(second).insertOne({ n: 2 });\nprint('again');"
    let before = openWindows()
    model.run()
    await yieldUntil { model.scriptGate?.pending != nil || !model.isRunning }
    #expect(model.scriptGate?.pending?.summary.namespace?.collection == first)
    let view = await hostView(QueryBuilderView(model: model), size: size, appearance: .light)
    var sheet = try #require(presented(containing: AXID.Confirm.confirm, showing: first, since: before))
    press(AXID.Confirm.confirm, in: sheet)
    try await waitUntil { model.console.contains { $0.text == "inserted" } }

    // A write to another collection asks again; Cancel declines it and the script stops there.
    await yieldUntil { model.scriptGate?.pending != nil || !model.isRunning }
    await settle(view)
    sheet = try #require(presented(containing: AXID.Confirm.cancel, showing: second, since: before))
    press(AXID.Confirm.cancel, in: sheet)
    try await waitUntil { !model.isRunning }
    #expect(model.scriptOutcome == .failed)
    #expect(!model.console.contains { $0.text == "again" })
}

@MainActor
@Test("Cancel stops a running query; Show More loads the next page", .spec("QRY-09"), .timeLimit(.minutes(3)))
func cancelAndShowMore() async throws {
    let connector = ScriptedDatabaseConnector()
    let model = await builder(connector)
    model.text = "db.orders.find()"
    connector.holdNextFind()
    model.run()
    await yieldUntil { connector.isHoldingFind }
    let running = await hostView(QueryBuilderView(model: model), size: size, appearance: .light)
    press(AXID.QueryBuilder.cancel, in: running)
    #expect(!model.isRunning)
    connector.releaseFind()

    await model.runAndWait()
    #expect(model.hasMore)
    let first = model.resultDocuments.count
    let loaded = await hostView(QueryBuilderView(model: model), size: size, appearance: .light)
    press(AXID.QueryBuilder.loadMore, in: loaded)
    try await waitUntil { model.resultDocuments.count > first }
}

@MainActor
@Test(
    "the console's Clear empties it, and a script that only prints leaves Results empty", .spec("QRY-10"),
    .timeLimit(.minutes(3)))
func consoleClearAndEmptyResults() async throws {
    let model = await builder()
    model.text = "print('hello')"
    await model.runAndWait()
    #expect(model.console.contains { $0.text == "hello" } && model.result == .idle)
    model.outputTab = .results
    let results = await hostView(QueryBuilderView(model: model), size: size, appearance: .light)
    // Nothing for the Results tab: no table, no "No Results", just the tab and the console's output kept.
    #expect(hostedElement(AXID.QueryBuilder.results, in: results) == nil)
    #expect(!shows("No Results", in: results))

    model.outputTab = .console
    let console = await hostView(QueryBuilderView(model: model), size: size, appearance: .light)
    press(AXID.QueryBuilder.clearConsole, in: console)
    #expect(model.console.isEmpty)
}

@MainActor
@Test("a problem under the editor goes away with Dismiss", .spec("QRY-05"))
func dismissProblem() async throws {
    let model = await builder()
    #expect(await model.save(name: "  ", folder: nil, global: true) == nil)
    let view = await hostView(QueryBuilderView(model: model), size: size, appearance: .light)
    #expect(model.problem != nil)
    press(label: "Dismiss", in: view)
    #expect(model.problem == nil)
}

@MainActor
@Test(
    "a saved query opens when picked; its menu renames it, and deletes it once confirmed",
    .spec("QRY-05"), .timeLimit(.minutes(3)))
func savedQueryRows() async throws {
    let store = InMemorySavedQueries()
    try await store.save(SavedQuery(name: "Paid", scope: .global, text: "{ status: 'paid' }"))
    let model = await builder(store: store)
    var opened: [SavedQuery] = []
    let list = await hostView(
        SavedQueriesResults(model: model) { opened.append($0) }.padding(12), size: CGSize(width: 340, height: 304),
        appearance: .light)
    press(AXID.QueryBuilder.savedQuery("Paid"), in: list)
    #expect(opened.map(\.name) == ["Paid"])

    let menu = contextMenu(on: AXID.QueryBuilder.savedQuery("Paid"), in: list)
    #expect(titles(of: menu) == ["Rename…", "Delete…"])
    choose("Rename…", in: menu)
    #expect(model.renaming?.name == "Paid")
    model.renaming = nil
    choose("Delete…", in: menu)
    #expect(model.deleting?.name == "Paid" && model.savedQueries.count == 1)  // asks first (QA F-M11-2)
    let asked = try #require(model.deleting)
    model.deleting = nil  // the dialog's dismissal, before its Delete runs
    await model.confirmDelete(asked)
    #expect(model.savedQueries.isEmpty)
}
