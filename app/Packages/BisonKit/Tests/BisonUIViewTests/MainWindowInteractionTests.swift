import AppKit
import BisonAXID
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SnapshotTesting
import SuiteCore
import SuiteTestSupport
import SwiftUI
import Testing

@testable import BisonUI

@MainActor
private func snapshot(
    _ view: some View, _ name: String, _ appearance: SnapshotAppearance, size: CGSize, testName: String = #function
) {
    assertHostedSnapshot(
        of: view, size: size, appearance: appearance, as: .image(precision: 0.995, perceptualPrecision: 0.98),
        named: "\(name)-\(appearance.rawValue)", testName: testName)
}

private let local = ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017")
private let detailSize = CGSize(width: 800, height: 420)

@MainActor
@Test(
    "the New menu makes a connection, a dashboard or a query, or opens a dashboards folder",
    .spec("UI-01", "DSH-06", "QRY-09"), .timeLimit(.minutes(3)))
func newMenuItems() async throws {
    let workspace = WorkspaceModel(connections: [local], connector: InMemoryDatabaseConnector())
    let dashboards = DashboardsModel(
        workspace: workspace, library: DashboardLibrary(store: InMemoryDashboards()), clock: TestClock())
    let builder = QueryBuilderModel(
        workspace: workspace, store: InMemorySavedQueries(), clock: TestClock(), abandonedRuns: { 0 })
    builder.text = "db.orders.find()"
    let menu = await contextMenu(with: NewItemCommands(model: workspace, queryBuilder: builder, dashboards: dashboards))
    #expect(titles(of: menu) == ["New Connection…", "New Dashboard", "Open Dashboards Folder…", "New Query"])

    choose("New Connection…", in: menu)
    #expect(workspace.editor != nil)
    workspace.cancelEditor()
    choose("New Dashboard", in: menu)
    try await waitUntil { dashboards.summaries.count == 1 && dashboards.current?.isEditing == true }
    choose("Open Dashboards Folder…", in: menu)
    #expect(dashboards.isChoosingFolder)
    choose("New Query", in: menu)
    #expect(builder.text.isEmpty && workspace.selection == .queryBuilder)
    // A host without dashboards or the Query Builder offers only a connection.
    #expect(titles(of: await contextMenu(with: NewItemCommands(model: workspace))) == ["New Connection…"])
}

@MainActor
@Test("with no connections, the window's New Connection button opens the editor", .spec("UI-01", "UI-05"))
func emptyWindowNewConnection() async {
    let model = WorkspaceModel(connector: InMemoryDatabaseConnector())
    let detail = await hostView(DetailView(model: model), size: detailSize, appearance: .light)
    press(AXID.Main.newConnectionButton, in: detail)
    #expect(model.editor != nil)
}

@MainActor
@Test(
    "Connect on a collection that isn't open connects it; Try Again on a failed connection tries again",
    .spec("UI-02"), .timeLimit(.minutes(3)))
func detailConnectButtons() async throws {
    let connector = ScriptedDatabaseConnector()
    let model = WorkspaceModel(connections: [local], connector: connector)
    model.selection = .collection(local.id, database: "qa_shop", name: "orders")
    let collection = await hostView(DetailView(model: model), size: detailSize, appearance: .light)
    press(label: "Connect", in: collection)
    try await waitUntil { model.node(local.id)?.state == .connected }
    #expect(model.expandedConnections.contains(local.id))

    await model.disconnect(local.id)
    connector.failConnect(with: Problem(title: "Can't reach localhost", message: "Connection refused."))
    await model.connect(local.id)
    model.selection = .connection(local.id)
    let failed = await hostView(DetailView(model: model), size: detailSize, appearance: .light)
    #expect(hostedElement(AXID.Detail.connectButton, in: failed)?.label == "Try Again")
    connector.failConnect(with: nil)
    press(AXID.Detail.connectButton, in: failed)
    try await waitUntil { model.node(local.id)?.state == .connected }
}

// QA F-M4-1: it showed only the namespace and Connect, whatever its connection was doing, and on any connection.
@MainActor
@Test(
    "a collection whose connection isn't open names that connection and follows what it's doing", .spec("UI-02"),
    .timeLimit(.minutes(3)))
func closedConnectionCollection() async throws {
    let connector = ScriptedDatabaseConnector()
    let model = WorkspaceModel(connections: [local], connector: connector)
    model.selection = .collection(local.id, database: "qa_shop", name: "orders")
    let view = await hostView(DetailView(model: model), size: detailSize, appearance: .light)
    #expect(shows("on “Local”", in: view) && shows("Connect to browse this collection.", in: view))
    connector.failConnect(
        with: Problem(
            title: "Can't read the SSH private key", message: "x", recoverySuggestion: "Choose the key again."))
    await model.connect(local.id)
    await settle(view)
    #expect(shows("Can't read the SSH private key", in: view) && shows("Choose the key again.", in: view))
    #expect(hostedElement(AXID.Detail.connectButton, in: view)?.label == "Try Again")
    connector.failConnect(with: nil)
    connector.holdNextConnect()
    press(AXID.Detail.connectButton, in: view)
    try await waitWhile { !connector.isHoldingConnect }
    await settle(view)
    #expect(shows("Connecting…", in: view) && hostedElement(AXID.Detail.cancelConnect, in: view) != nil)
    connector.releaseConnect()
    try await waitUntil { model.node(local.id)?.state == .connected }
}

// QA F-M18-2: the sidebar said "Connected" long after the server had stopped.
@MainActor
@Test(
    "a connection whose server stops answering says so in the sidebar, and recovers by itself",
    .spec("UI-02", "CONN-06"),
    .timeLimit(.minutes(3)))
func unreachableServer() async throws {
    let connector = ScriptedDatabaseConnector()
    let model = WorkspaceModel(connections: [local], connector: connector)
    await model.connect(local.id)
    try await waitWhile { !connector.isWatchingReachability }
    #expect(model.node(local.id)?.isUnreachable == false)
    connector.setServerReachable(false)
    try await waitUntil { model.node(local.id)?.isUnreachable == true }
    #expect(model.node(local.id)?.state == .connected)  // the session stays: the driver reconnects on its own
    let row = await hostView(
        ConnectionStateIndicator(state: .connected, unreachableHost: "localhost:27017"),
        size: CGSize(width: 40, height: 20))
    #expect(
        hostedElements(in: row).contains {
            $0.label == "Can't reach localhost:27017 now. Tallhorn reconnects when it's back."
        })
    connector.setServerReachable(true)
    try await waitUntil { model.node(local.id)?.isUnreachable == false }
    connector.setServerReachable(false)
    try await waitUntil { model.node(local.id)?.isUnreachable == true }
    await model.disconnect(local.id)
    #expect(model.node(local.id)?.isUnreachable == false)
    try await waitWhile { connector.isWatchingReachability }  // the watch ends with the session
}

// QA F-M2-1: a connection still connecting couldn't be stopped, and nothing said for how long it had been trying.
@MainActor
@Test(
    "a connect under way shows Cancel in the pane, Cancel Connecting in the row's menu, and both stop it",
    .spec("UI-02", "CONN-05"), .timeLimit(.minutes(3)))
func cancelConnecting() async throws {
    let connector = ScriptedDatabaseConnector()
    let model = WorkspaceModel(connections: [local], connector: connector)
    model.selection = .connection(local.id)
    connector.holdNextConnect()
    let connecting = Task { await model.connectSelection() }
    try await waitWhile { !connector.isHoldingConnect }
    #expect(model.isSelectionConnecting && !model.canConnectSelection && model.node(local.id)?.connectingSince != nil)
    let detail = await hostView(DetailView(model: model), size: detailSize, appearance: .light)
    #expect(hostedElement(AXID.Detail.cancelConnect, in: detail)?.label == "Cancel")
    press(AXID.Detail.cancelConnect, in: detail)
    try await waitUntil { model.node(local.id)?.state == .disconnected }
    #expect(model.node(local.id)?.connectingSince == nil && model.canConnectSelection)
    connector.releaseConnect()
    await connecting.value
    #expect(model.node(local.id)?.state == .disconnected)  // the late client is closed, never installed

    connector.holdNextConnect()
    let again = Task { await model.connect(local.id) }
    try await waitWhile { !connector.isHoldingConnect }
    let menu = await contextMenu(with: ConnectionMenu(node: try #require(model.node(local.id)), model: model))
    #expect(titles(of: menu).first == "Cancel Connecting")
    choose("Cancel Connecting", in: menu)
    try await waitUntil { model.node(local.id)?.state == .disconnected }
    connector.releaseConnect()
    await again.value
    await model.connect(local.id)
    #expect(model.node(local.id)?.state == .connected && model.node(local.id)?.connectingSince == nil)
}

@MainActor
@Test(
    "a database selected while its connection is closed names it and its connection", .tags(.snapshot),
    .spec("UI-02", "UI-08"), arguments: SnapshotAppearance.allCases)
func databaseWithoutConnection(appearance: SnapshotAppearance) async {
    let model = WorkspaceModel(connections: [local], connector: InMemoryDatabaseConnector())
    model.selection = .database(local.id, "qa_shop")
    #expect(model.overview(of: "qa_shop", connection: local.id) == nil)
    snapshot(DetailView(model: model), "databaseNotConnected", appearance, size: CGSize(width: 600, height: 400))
}

@MainActor
@Test(
    "a database opens from the connection overview's menu, and a collection's section from the database overview's",
    .spec("UI-08", "UI-09"), .timeLimit(.minutes(3)))
func overviewMenusOpen() async throws {
    let model = WorkspaceModel(connections: [local], connector: InMemoryDatabaseConnector())
    await model.setExpanded(true, connection: local.id)
    model.selection = .connection(local.id)
    await model.overview(of: local.id)?.load()
    let connection = await hostView(DetailView(model: model), size: detailSize, appearance: .light)
    let databaseMenu = contextMenu(onText: "qa_shop", in: connection)
    #expect(titles(of: databaseMenu) == ["Open", "Copy Name"])
    choose("Open", in: databaseMenu)
    try await waitUntil { model.selection == .database(local.id, "qa_shop") }

    await model.overview(of: "qa_shop", connection: local.id)?.load()
    let database = await hostView(DetailView(model: model), size: detailSize, appearance: .light)
    let collectionMenu = contextMenu(onText: "orders", in: database)
    #expect(
        titles(of: collectionMenu) == [
            "Open", "Open Documents", "Open Aggregation", "Open Indexes", "Copy Name", "Refresh Statistics",
        ])
    choose("Open Aggregation", in: collectionMenu)
    try await waitUntil {
        model.selection == .section(local.id, database: "qa_shop", collection: "orders", .aggregation)
    }
    #expect(model.activeTab?.section == .aggregation)
}
