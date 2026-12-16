import AppKit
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
private final class PaneCalls {
    var run = 0
    var cancel = 0
    var query = 0
    var results = 0

    func commands(isRunning: Bool = false) -> QueryPaneCommands {
        QueryPaneCommands(
            runTitle: "Run Query", isRunning: isRunning, run: { self.run += 1 }, cancel: { self.cancel += 1 },
            goToQuery: { self.query += 1 }, goToResults: { self.results += 1 })
    }
}

@MainActor
@Test(
    "the Query menu holds every query and documents command, with shortcuts, for the pane on screen",
    .spec("UI-06", "NFR-09"), .timeLimit(.minutes(3)))
func queryMenu() async throws {
    // QA F-M5-2: none of these were in the menu bar; F-M16-1: nothing moved focus between the panes.
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let documents = DocumentsModel(namespace: orders, client: client, clock: TestClock())
    await documents.reload()
    let workspace = WorkspaceModel(connector: connector)
    let calls = PaneCalls()
    let menu = await contextMenu(
        with: QueryCommands(workspace: workspace, paneOverride: calls.commands(), documentsOverride: documents))
    #expect(
        titles(of: menu) == [
            "Run Query", "Cancel", "Go to Query", "Go to Results", "Go to Sidebar", "Count Documents", "Previous Page",
            "Next Page", "Insert Document…", "Explain…", "Export…", "Copy As", "Show as Table", "Show as Tree",
            "Show as JSON", "Query History…",
        ])
    func item(_ title: String) -> NSMenuItem? { menu?.items.first { $0.title == title } }
    #expect(item("Run Query")?.keyEquivalent == "\r")
    #expect(item("Go to Query")?.keyEquivalent == "l")
    #expect(item("Next Page")?.keyEquivalent == "]")
    #expect(item("Show as JSON")?.keyEquivalent == "3")
    #expect(item("Cancel")?.isEnabled == false)  // nothing is running
    #expect(item("Count Documents")?.isEnabled == false)  // no filter: the status shows the estimate
    // Nothing selected: the formats are off.
    #expect(item("Copy As")?.submenu?.items.contains { $0.isEnabled } != true)

    choose("Run Query", in: menu)
    choose("Go to Query", in: menu)
    choose("Go to Results", in: menu)
    #expect(calls.run == 1 && calls.query == 1 && calls.results == 1)
    choose("Go to Sidebar", in: menu)
    #expect(workspace.sidebarFocusRequest == 1)
    choose("Show as Tree", in: menu)
    #expect(documents.viewMode == .tree)
    choose("Query History…", in: menu)
    #expect(documents.showsHistory)
    choose("Export…", in: menu)
    #expect(documents.presentedExport != nil)
    choose("Insert Document…", in: menu)
    #expect(documents.editor != nil)
    choose("Next Page", in: menu)
    try await waitUntil { documents.lastPage?.range?.lowerBound == 51 }

    let running = await contextMenu(
        with: QueryCommands(workspace: workspace, paneOverride: calls.commands(isRunning: true)))
    choose("Cancel", in: running)
    #expect(calls.cancel == 1)
    // Without a Documents pane (the Query Builder, a pipeline), its own commands are off.
    #expect(running?.items.first { $0.title == "Next Page" }?.isEnabled == false)
}
