import AppKit
import BisonAXID
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteDesign
import SuiteTestSupport
import SwiftUI
import Testing

@testable import BisonUI

private let local = ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017")

@MainActor
@Test(
    "a connected connection's menu refreshes, disconnects, edits, duplicates and asks before deleting",
    .spec("UI-02"), .timeLimit(.minutes(3)))
func connectedConnectionMenu() async throws {
    let connector = ScriptedDatabaseConnector()
    let model = WorkspaceModel(connections: [local], connector: connector)
    await model.setExpanded(true, connection: local.id)
    let menu = await contextMenu(with: ConnectionMenu(node: try #require(model.node(local.id)), model: model))
    #expect(titles(of: menu) == ["Refresh", "Disconnect", "Edit…", "Duplicate", "Delete…"])

    choose("Edit…", in: menu)
    #expect(model.editor?.name == "Local")
    model.cancelEditor()
    choose("Duplicate", in: menu)
    #expect(model.editor?.name == "Local Copy")
    model.cancelEditor()
    choose("Delete…", in: menu)
    #expect(model.pendingDeletion == local.id)  // asks first; nothing is deleted yet
    #expect(model.node(local.id) != nil)
    model.cancelDelete()

    connector.setCatalog(["fresh": []])
    choose("Refresh", in: menu)
    try await waitUntil { model.node(local.id)?.databases.map(\.info.name) == ["fresh"] }
    choose("Disconnect", in: menu)
    try await waitUntil { model.node(local.id)?.state == .disconnected }
}

@MainActor
@Test(
    "a failed connection's menu connects it again; one that's connecting can be stopped or edited", .spec("UI-02"),
    .timeLimit(.minutes(3)))
func idleAndConnectingConnectionMenus() async throws {
    let connector = ScriptedDatabaseConnector()
    connector.failConnect(with: Problem(title: "Can't reach localhost", message: "Connection refused."))
    let model = WorkspaceModel(connections: [local], connector: connector)
    await model.connect(local.id)
    let failed = try #require(model.node(local.id))
    guard case .failed(let problem) = failed.state else {
        Issue.record("expected a failed connection, got \(failed.state)")
        return
    }
    #expect(problem.title == "Can't reach localhost")
    let menu = await contextMenu(with: ConnectionMenu(node: failed, model: model))
    #expect(titles(of: menu) == ["Connect", "Edit…", "Duplicate", "Delete…"])
    connector.failConnect(with: nil)
    choose("Connect", in: menu)
    try await waitUntil { model.node(local.id)?.state == .connected }
    #expect(model.expandedConnections.contains(local.id))

    var connecting = try #require(model.node(local.id))
    connecting.state = .connecting
    #expect(
        titles(of: await contextMenu(with: ConnectionMenu(node: connecting, model: model))) == [
            "Cancel Connecting", "Edit…", "Duplicate", "Delete…",
        ])
}

@MainActor
@Test(
    "Retry on a database whose collections couldn't be listed lists them again", .spec("UI-02"), .timeLimit(.minutes(3))
)
func retryListingCollections() async throws {
    let connector = ScriptedDatabaseConnector()
    let model = WorkspaceModel(connections: [local], connector: connector)
    await model.setExpanded(true, connection: local.id)
    connector.failListCollections(with: Problem(title: "Not authorized", message: "listCollections denied"))
    await model.setExpanded(true, database: "qa_types", connection: local.id)
    let host = await hostView(SidebarView(model: model), size: CGSize(width: 280, height: 360), appearance: .light)
    #expect(hostedElement(AXID.Sidebar.error, in: host)?.label == "Not authorized")

    connector.failListCollections(with: nil)
    press(AXID.Sidebar.retry, in: host)
    try await waitUntil {
        model.node(local.id)?.databases.first { $0.info.name == "qa_types" }?.collections.value?.map(\.name)
            == ["all_types"]
    }
}

@MainActor
@Test(
    "a database left open lists its collections through its Loading row, which the listing replaces", .spec("UI-02"),
    .timeLimit(.minutes(3)))
func openDatabaseListsThroughItsLoadingRow() async throws {
    let connector = ScriptedDatabaseConnector()
    let model = WorkspaceModel(connections: [local], connector: connector)
    await model.setExpanded(true, connection: local.id)
    // Open from an earlier launch, so nothing has listed it: its "Loading…" row does. The listing under way replaces
    // that row, cancelling the row's task, while a remote server hasn't answered yet.
    connector.holdNextListCollections()
    model.expandedDatabases.insert(.init(local.id, "qa_types"))
    let collections = { model.node(local.id)?.databases.first { $0.info.name == "qa_types" }?.collections }
    let host = await hostView(SidebarView(model: model), size: CGSize(width: 280, height: 360), appearance: .light)
    // A listing the row's cancellation reached ends at once (as it did, "Something went wrong").
    try await waitWhile { !connector.isHoldingListCollections && collections()?.problem == nil }
    await settle(host)
    connector.releaseListCollections()
    try await waitUntil { collections()?.value != nil || collections()?.problem != nil }
    #expect(collections()?.value?.map(\.name) == ["all_types"])
    await settle(host)
    #expect(hostedElement(AXID.Sidebar.error, in: host) == nil)
}

/// The sidebar lines a row's disclosure chevron up with the row's first text baseline: the connected dot's own baseline,
/// 3 pt above the name's, put the chevron that much above the row's center (seen most on macOS 27, from TestFlight).
@MainActor
@Test(
    "a connection row's baseline is its name's in every state, so the disclosure chevron stays centered",
    .spec("UI-02"), .timeLimit(.minutes(3)))
func connectionRowKeepsItsNamesBaseline() async throws {
    let model = WorkspaceModel(connections: [local], connector: ScriptedDatabaseConnector())
    await model.connect(local.id)
    let connected = try #require(model.node(local.id))
    func firstBaseline(_ view: some View) -> (baseline: CGFloat, height: CGFloat) {
        let host = NSHostingView(rootView: view.frame(width: 260))
        host.frame.size = host.fittingSize
        host.layoutSubtreeIfNeeded()
        return (host.firstBaselineOffsetFromTop, host.fittingSize.height)
    }
    let name = firstBaseline(Label(local.name, systemImage: "server.rack"))
    var accessorized = connected
    accessorized.profile.isReadOnly = true
    accessorized.profile.environment = .production
    let states: [ConnectionNode.State] = [
        .disconnected, .connecting, .connected, .failed(Problem(title: "Can't reach localhost", message: "")),
    ]
    for base in [connected, accessorized] {
        for state in states {
            var node = base
            node.state = state
            let row = firstBaseline(ConnectionLabel(node: node))
            let expected = name.baseline + (row.height - name.height) / 2
            #expect(abs(row.baseline - expected) < 0.01, "\(state), read-only: \(node.profile.isReadOnly)")
        }
    }
    var unreachable = connected
    unreachable.isUnreachable = true
    let row = firstBaseline(ConnectionLabel(node: unreachable))
    #expect(abs(row.baseline - (name.baseline + (row.height - name.height) / 2)) < 0.01, "unreachable")
}

@MainActor
@Test("a collection in Recents opens it again", .spec("UI-02", "UI-03"))
func recentCollectionOpens() async throws {
    let model = WorkspaceModel(connections: [local], connector: InMemoryDatabaseConnector())
    await model.setExpanded(true, connection: local.id)
    model.selection = .collection(local.id, database: "qa_shop", name: "users")
    model.selection = .collection(local.id, database: "qa_shop", name: "orders")
    model.selection = .database(local.id, "qa_types")
    let host = await hostView(SidebarView(model: model), size: CGSize(width: 280, height: 420), appearance: .light)

    press(AXID.Sidebar.recent("qa_shop", "users", connection: local.name), in: host)
    #expect(
        model.selection?.collectionKind == .collection(connection: local.id, database: "qa_shop", collection: "users"))
    #expect(model.activeTab?.title == "users")
    #expect(model.recentTabs.map(\.title) == ["users", "orders"])  // and it moves to the top
}

/// Dashboards on disk, in a fresh folder standing in for Bison's own; deleting one removes its file outright instead
/// of moving it to the Trash.
@MainActor
private func dashboardsOnDisk() async throws -> (DashboardsModel, WorkspaceModel, URL) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bison-sidebar-\(UUID().uuidString)")
    let defaultFolder = directory.appendingPathComponent("Dashboards")
    try FileManager.default.createDirectory(at: defaultFolder, withIntermediateDirectories: true)
    let library = DashboardLibrary(
        settingsURL: directory.appendingPathComponent("Dashboards.json"), defaultFolder: defaultFolder,
        usesTrash: false)
    await library.ready()
    let workspace = WorkspaceModel(connections: [local], connector: InMemoryDatabaseConnector())
    let dashboards = DashboardsModel(workspace: workspace, library: library, clock: TestClock())
    await dashboards.reload()
    return (dashboards, workspace, directory)
}

@MainActor
@Test(
    "the Dashboards section makes a first dashboard; a dashboard's menu duplicates it and moves it to the Trash",
    .spec("DSH-01", "DSH-06"), .timeLimit(.minutes(3)))
func dashboardsSectionCommands() async throws {
    let (dashboards, workspace, directory) = try await dashboardsOnDisk()
    defer { try? FileManager.default.removeItem(at: directory) }
    #expect(dashboards.summaries.isEmpty)
    let host = await hostView(
        SidebarView(model: workspace, dashboards: dashboards), size: CGSize(width: 280, height: 420),
        appearance: .light)

    press(AXID.Sidebar.newDashboard, in: host)
    try await waitUntil { dashboards.summaries.count == 1 }
    let first = try #require(dashboards.summaries.first)
    await settle(host)
    let rowMenu = contextMenu(on: AXID.Sidebar.dashboard(first.id), in: host)
    #expect(titles(of: rowMenu) == ["Duplicate", "Show in Finder", "Move to Trash"])
    choose("Duplicate", in: rowMenu)
    try await waitUntil { dashboards.summaries.count == 2 }
    choose("Move to Trash", in: rowMenu)
    try await waitUntil { dashboards.summaries.count == 1 }
    #expect(dashboards.summaries.first?.id != first.id)
    #expect(dashboards.fileURL(for: first.id).map { FileManager.default.fileExists(atPath: $0.path) } == false)
}

@MainActor
@Test(
    "the dashboards folder's commands choose a folder, go back to Tallhorn's own and reload", .spec("DSH-01"),
    .timeLimit(.minutes(3)))
func dashboardFolderCommands() async throws {
    let (dashboards, _, directory) = try await dashboardsOnDisk()
    defer { try? FileManager.default.removeItem(at: directory) }
    let menu = await contextMenu(with: DashboardFolderCommands(dashboards: dashboards))
    // In Bison's own folder there's nothing to go back to.
    #expect(titles(of: menu) == ["Open Dashboards Folder…", "Show Dashboards Folder in Finder", "Reload Dashboards"])
    choose("Open Dashboards Folder…", in: menu)
    #expect(dashboards.isChoosingFolder)  // the sidebar's menu is in the main window already: nothing to bring back
    dashboards.isChoosingFolder = false

    let shared = directory.appendingPathComponent("Shared")
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    await dashboards.useFolder(shared)
    #expect(dashboards.library.folder == shared && !dashboards.library.isDefaultFolder)
    let chosen = await contextMenu(with: DashboardFolderCommands(dashboards: dashboards))
    #expect(titles(of: chosen).contains("Use Tallhorn's Dashboards Folder"))

    // A dashboard added to the folder by someone else (a git pull) appears on Reload.
    try await dashboards.library.store.save(Dashboard(title: "Pulled"), id: "pulled")
    #expect(dashboards.summaries.isEmpty)
    choose("Reload Dashboards", in: chosen)
    try await waitUntil { dashboards.summaries.map(\.title) == ["Pulled"] }

    choose("Use Tallhorn's Dashboards Folder", in: chosen)
    // Back in Bison's own folder, which has none.
    try await waitUntil { dashboards.library.isDefaultFolder && dashboards.summaries.isEmpty }
}

@MainActor
@Test(
    "database and collection rows have menus: overview, refresh, open a section, copy the name",
    .spec("UI-02"), .timeLimit(.minutes(3)))
func databaseAndCollectionMenus() async throws {
    // QA F-M4-9: only connection and dashboard rows had a context menu.
    let model = WorkspaceModel(connections: [local], connector: InMemoryDatabaseConnector())
    await model.setExpanded(true, connection: local.id)
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("bison.test.\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }

    let database = await contextMenu(
        with: SidebarDatabaseMenu(connection: local.id, database: "qa_shop", model: model, pasteboard: pasteboard))
    #expect(titles(of: database) == ["Show Overview", "Refresh Collections", "Copy Name"])
    choose("Show Overview", in: database)
    #expect(model.selection == .database(local.id, "qa_shop"))
    choose("Copy Name", in: database)
    #expect(pasteboard.string(forType: .string) == "qa_shop")
    choose("Refresh Collections", in: database)
    try await waitUntil {
        model.node(local.id)?.databases.first { $0.info.name == "qa_shop" }?.collections.value != nil
    }

    let kind = WorkspaceTab.Kind.collection(connection: local.id, database: "qa_shop", collection: "orders")
    let collection = await contextMenu(
        with: SidebarCollectionMenu(kind: kind, name: "orders", model: model, pasteboard: pasteboard))
    #expect(titles(of: collection) == ["Open Documents", "Open Aggregation", "Open Indexes", "Copy Name"])
    choose("Open Indexes", in: collection)
    #expect(model.selection == .section(local.id, database: "qa_shop", collection: "orders", .indexes))
    choose("Copy Name", in: collection)
    #expect(pasteboard.string(forType: .string) == "orders")
}

@MainActor
@Test("a connection row's tooltip names its host once", .spec("UI-02"), .timeLimit(.minutes(3)))
func connectionTooltipOnce() async throws {
    // QA F-M2-2: "10.255.255.1:27017, 10.255.255.1:27017".
    let profile = ConnectionProfile(name: "Lab", uri: "mongodb://lab.example:27017", isReadOnly: true)
    let model = WorkspaceModel(connections: [profile], connector: InMemoryDatabaseConnector())
    let host = await hostView(SidebarView(model: model), size: CGSize(width: 280, height: 200), appearance: .light)
    let row = try #require(hostedElement(AXID.Sidebar.connection("Lab"), in: host))
    #expect(row.help == "lab.example:27017")
}

@MainActor
@Test("the sidebar's filter field has its own identifier, not the list's", .spec("UI-02"), .timeLimit(.minutes(3)))
func sidebarFilterIdentifier() async throws {
    // QA re-check: the list's identifier, applied after the filter's inset, named the filter field "sidebar.list".
    let model = WorkspaceModel(connections: [local], connector: InMemoryDatabaseConnector())
    let host = await hostView(SidebarView(model: model), size: CGSize(width: 280, height: 360), appearance: .light)
    let filter = try #require(hostedElement(AXID.Sidebar.filter, in: host))
    #expect(filter.role == NSAccessibility.Role.textField.rawValue)
    #expect(
        !hostedElements(in: host).contains {
            $0.identifier == AXID.Sidebar.list && $0.role == NSAccessibility.Role.textField.rawValue
        })
}

@MainActor
@Test(
    "a connection's icon takes the row's text color while selected, so it doesn't vanish into the highlight",
    .spec("UI-02", "CONN-08"), .timeLimit(.minutes(3)))
func connectionIconOnTheHighlight() async throws {
    #expect(ConnectionLabel.iconColor(.none, isSelected: false) == .accent)
    #expect(ConnectionLabel.iconColor(.orange, isSelected: false) == .connection(.orange))
    for color in ConnectionColor.allCases {
        #expect(ConnectionLabel.iconColor(color, isSelected: true) == .text, "\(color)")
    }
    // Each way of drawing it, hosted: the label still reads as the connection.
    let model = WorkspaceModel(connections: [local], connector: ScriptedDatabaseConnector())
    let node = try #require(model.node(local.id))
    for isSelected in [false, true] {
        let view = await hostView(
            ConnectionLabel(node: node, isSelected: isSelected), size: CGSize(width: 260, height: 32))
        #expect(shows("Local", in: view))
    }
}

@MainActor
@Observable
private final class SearchText {
    var text = "orders"
}

/// A search field over `SearchText`, as the sidebar, overview, history and builder fields use it.
private struct SearchFieldHarness: View {
    @Bindable var search: SearchText

    var body: some View {
        SearchField(text: $search.text, clearLabel: "Clear Filter", clearIdentifier: "harness.clear") {
            TextField("Filter", text: $search.text).accessibilityIdentifier("harness.field")
        }
        .padding()
    }
}

@MainActor
@Test(
    "a search field's clear button empties it and goes away; the field keeps its own identifier", .spec("UI-02"),
    .timeLimit(.minutes(3)))
func searchFieldClears() async {
    let search = SearchText()
    let view = await hostView(SearchFieldHarness(search: search), size: CGSize(width: 240, height: 60))
    #expect(hostedElement("harness.field", in: view) != nil)
    press("harness.clear", in: view)
    #expect(search.text.isEmpty)
    await settle(view)
    #expect(hostedElement("harness.clear", in: view) == nil)
}
