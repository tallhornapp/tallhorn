import AppKit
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

private let orders = MongoNamespace(database: "qa_shop", collection: "orders")

@MainActor
private func documents() async throws -> DocumentsModel {
    let client = try await ScriptedDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(namespace: orders, client: client, clock: TestClock())
    await model.run()
    return model
}

@MainActor
@Test(
    "Options shows the rest of the query; Fewer Options hides it; Run runs what's in the bar", .spec("QRY-01"),
    .timeLimit(.minutes(3)))
func queryBarButtons() async throws {
    let model = try await documents()
    let bar = await hostView(QueryBar(model: model), size: CGSize(width: 820, height: 150), appearance: .light)
    #expect(!shows("Sort", in: bar))
    press(AXID.Query.options, in: bar)
    await settle(bar)
    #expect(hostedElement(AXID.Query.options, in: bar)?.label == "Fewer Options")
    #expect(shows("Sort", in: bar) && shows("Collation", in: bar))
    press(AXID.Query.options, in: bar)
    await settle(bar)
    #expect(hostedElement(AXID.Query.options, in: bar)?.label == "Options")

    model.draft = QueryDraft(filter: "{ status: 'paid' }")
    press(AXID.Query.run, in: bar)
    try await waitUntil { !model.applied.filter.isEmpty && !model.page.isLoading }
    #expect(model.lastPage?.documents.count == 48)
}

/// A history of qa_shop.orders with one query run on it.
@MainActor
private func history() async -> QueryHistoryModel {
    let model = QueryHistoryModel(
        connectionID: UUID(), namespace: orders, store: InMemoryQueryHistory(), clock: TestClock())
    await model.record(.find(connectionID: model.connectionID, namespace: orders, filter: "{ status: 'paid' }"))
    await model.reload()
    return model
}

@MainActor
@Test("an earlier query's menu runs it again, pins it and deletes it", .spec("QRY-04"), .timeLimit(.minutes(3)))
func historyEntryMenu() async throws {
    let model = await history()
    var ran: [QueryHistoryEntry] = []
    let list = await hostView(
        QueryHistoryView(model: model) { ran.append($0) }, size: CGSize(width: 440, height: 360), appearance: .light)
    let menu = contextMenu(on: AXID.History.entry("{ status: 'paid' }"), in: list)
    #expect(titles(of: menu) == ["Run", "Pin", "Delete"])
    choose("Run", in: menu)
    #expect(ran.map(\.filter) == ["{ status: 'paid' }"])
    choose("Pin", in: menu)
    try await waitUntil { model.entries.value?.first?.isPinned == true }
    choose("Delete", in: menu)
    try await waitUntil { model.entries.value?.isEmpty == true }
}

@MainActor
@Test("a history search that matches nothing says so", .spec("QRY-04"), .timeLimit(.minutes(3)))
func historySearchWithoutMatches() async throws {
    let model = await history()
    model.searchText = "refunded"
    await model.reload()
    #expect(model.hasNoSearchResults)
    let list = await hostView(
        QueryHistoryView(model: model) { _ in }, size: CGSize(width: 440, height: 360), appearance: .light)
    #expect(shows("No Matches", in: list) && shows("No earlier query contains these words.", in: list))
}
