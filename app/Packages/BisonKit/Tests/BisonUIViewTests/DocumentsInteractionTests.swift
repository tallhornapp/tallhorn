import AppKit
import BSONCore
import BisonAXID
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import SuiteUI
import SwiftUI
import Testing

@testable import BisonUI

private let orders = MongoNamespace(database: "qa_shop", collection: "orders")
private let users = MongoNamespace(database: "qa_shop", collection: "users")
private let size = CGSize(width: 820, height: 360)

/// The Documents model of `namespace` on a scripted server, first page loaded.
@MainActor
private func documents(
    _ connector: ScriptedDatabaseConnector = ScriptedDatabaseConnector(), _ namespace: MongoNamespace = orders
) async throws -> DocumentsModel {
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(namespace: namespace, client: client, clock: TestClock())
    await model.reload()
    return model
}

/// The view with its grid already built from the current page (normally built off the main actor).
@MainActor
private func host(_ model: DocumentsModel) async -> NSView {
    let grid = DocumentGrid.build(from: model.lastPage?.documents ?? [], revision: model.revision)
    return await hostView(DocumentsView(model: model, initialGrid: grid), size: size, appearance: .light)
}

/// The grid's controller in a hosted Documents view: its view sits in the responder chain under it.
@MainActor
private func gridController(in view: NSView) -> DataGridController? {
    func search(_ view: NSView) -> DataGridController? {
        if let controller = view.nextResponder as? DataGridController { return controller }
        return view.subviews.lazy.compactMap(search).first
    }
    return search(view)
}

@MainActor
@Test("Try Again after a failed query runs it again", .spec("QRY-01"), .timeLimit(.minutes(3)))
func tryAgainAfterFailure() async throws {
    let connector = ScriptedDatabaseConnector()
    connector.failFind(with: Problem(title: "Can't reach the server", message: "Connection refused."))
    let model = try await documents(connector)
    #expect(model.page.problem?.title == "Can't reach the server")
    let view = await host(model)
    connector.failFind(with: nil)
    press(label: "Try Again", in: view)
    try await waitUntil { model.lastPage?.documents.isEmpty == false }
}

@MainActor
@Test(
    "a filter that matches nothing offers Clear Filter, which shows every document again", .spec("QRY-01"),
    .timeLimit(.minutes(3)))
func clearFilterFromNoMatches() async throws {
    let model = try await documents()
    model.draft = QueryDraft(filter: "{ status: 'nope' }")
    await model.run()
    #expect(model.lastPage?.documents.isEmpty == true && !model.applied.filter.isEmpty)
    let view = await host(model)
    press(AXID.Documents.clearFilter, in: view)
    try await waitUntil { model.applied.filter.isEmpty && model.lastPage?.documents.isEmpty == false }
}

@MainActor
@Test(
    "Insert Document, in an empty collection or the status bar, opens the editor on a new document",
    .spec("EDT-01"), .timeLimit(.minutes(3)))
func insertDocumentButtons() async throws {
    let model = try await documents(ScriptedDatabaseConnector(documents: [:]))
    #expect(model.isEmptyCollection)
    let view = await host(model)
    press(label: "Insert Document", in: view)  // the empty state's, first on screen
    #expect(model.editor?.isInsert == true)
    model.editor = nil
    press(AXID.Documents.insert, in: view)
    #expect(model.editor?.isInsert == true)
}

@MainActor
@Test(
    "Explain shows how the server runs the query, and Export opens the export sheet", .spec("EXP-01", "IO-01"),
    .timeLimit(.minutes(3)))
func explainAndExportButtons() async throws {
    let connector = ScriptedDatabaseConnector()
    connector.setExplainResult(["queryPlanner": ["winningPlan": ["stage": "COLLSCAN"]], "ok": 1])
    let namespace = MongoNamespace(database: "qa_shop", collection: "only_\(UUID().uuidString.prefix(8))")
    let model = try await documents(connector, namespace)
    let view = await host(model)
    var before = openWindows()
    press(AXID.Explain.button, in: view)
    try await waitUntil { model.presentedExplain != nil }
    await settle(view)
    #expect(presented(containing: AXID.Explain.sheet, showing: namespace.description, since: before) != nil)
    model.presentedExplain = nil
    await settle(view)

    before = openWindows()
    press(AXID.Export.button, in: view)
    await settle(view)
    #expect(presented(containing: AXID.Export.sheet, showing: namespace.collection, since: before) != nil)
}

@MainActor
@Test("Next Page and Previous Page move through the results", .spec("DOC-04"), .timeLimit(.minutes(3)))
func pagingButtons() async throws {
    let model = try await documents()
    let first = try #require(model.lastPage?.documents.first?["_id"])
    let view = await host(model)
    press(AXID.Documents.next, in: view)
    try await waitUntil { model.lastPage?.documents.first?["_id"] != first && !model.page.isLoading }
    await settle(view)
    press(AXID.Documents.previous, in: view)
    try await waitUntil { model.lastPage?.documents.first?["_id"] == first && !model.page.isLoading }
}

@MainActor
@Test(
    "Count counts a filter's matches, and Stop Counting gives up on a slow count", .spec("DOC-05"),
    .timeLimit(.minutes(3)))
func countAndStopCounting() async throws {
    let connector = ScriptedDatabaseConnector()
    let model = try await documents(connector)
    model.draft = QueryDraft(filter: "{ status: 'paid' }")
    await model.run()
    let view = await host(model)
    connector.holdNextCount()
    press(AXID.Query.count, in: view)
    await yieldUntil { connector.isHoldingCount }  // the count is running on the server
    #expect(model.matchCount.isLoading)
    await settle(view)
    #expect(hostedElement(AXID.Query.count, in: view)?.label == "Stop Counting")
    press(AXID.Query.count, in: view)
    #expect(model.matchCount == .idle)
    connector.releaseCount()

    await settle(view)
    press(AXID.Query.count, in: view)
    try await waitUntil { model.matchCount.value != nil }
    #expect(model.matchCount.value == 48)
}

@MainActor
@Test("a nested value's chip in the grid opens that field in the tree", .spec("DOC-01"), .timeLimit(.minutes(3)))
func chipDrillsIntoTree() async throws {
    let model = try await documents(ScriptedDatabaseConnector(), users)
    let view = await host(model)
    let controller = try #require(gridController(in: view))
    let column = try #require(controller.tableView.tableColumns.firstIndex { $0.identifier.rawValue == "profile" })
    let cell = try #require(controller.tableView.view(atColumn: column, row: 0, makeIfNecessary: true))
    func buttons(_ view: NSView) -> [NSButton] {
        view.subviews.flatMap { ($0 as? NSButton).map { [$0] } ?? [] + buttons($0) }
    }
    let chip = try #require(buttons(cell).first)
    chip.performClick(nil)
    #expect(model.viewMode == .tree)
}

@MainActor
@Test(
    "a cell edited in the grid saves that field of that document, then shows it", .spec("EDT-04"),
    .timeLimit(.minutes(3)))
func inlineCellEditSaves() async throws {
    let connector = ScriptedDatabaseConnector()
    let model = try await documents(connector, users)
    let view = await host(model)
    let controller = try #require(gridController(in: view))
    let column = try #require(controller.tableView.tableColumns.firstIndex { $0.identifier.rawValue == "name" })
    #expect(controller.beginEditing(row: 0, column: column))
    let field = try #require(
        (controller.tableView.view(atColumn: column, row: 0, makeIfNecessary: false) as? NSTableCellView)?.textField)
    field.stringValue = "Renamed"
    controller.controlTextDidEndEditing(
        Notification(
            name: NSControl.textDidEndEditingNotification, object: field,
            userInfo: ["NSTextMovement": NSTextMovement.return.rawValue]))
    try await waitUntil { model.lastPage?.documents.first?["name"] == .string("Renamed") }
    #expect(connector.documents(in: users).first?["name"] == .string("Renamed"))
    #expect(connector.documents(in: users).first?["email"] == .string("user0@example.com"))  // only that field
}
