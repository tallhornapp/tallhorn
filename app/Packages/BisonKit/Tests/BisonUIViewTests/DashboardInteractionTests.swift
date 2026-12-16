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

private let sample = ConnectionProfile(name: "Sample", uri: "mongodb://sample")
private let production = ConnectionProfile(name: "Prod", uri: "mongodb://prod", environment: .production)
private let size = CGSize(width: 1000, height: 700)

private func widget(_ id: String, connection: String = "Sample", query: String = "db.orders.countDocuments({})")
    -> DashboardWidget
{
    DashboardWidget(
        id: id, title: "Widget \(id)", kind: .metric(MetricSpec()),
        source: DataSource(connection: connection, database: "qa_shop", query: query), width: 1)
}

/// A dashboard of `widgets` on the sample connection (and production), kept in memory.
@MainActor
private func dashboard(
    _ widgets: [DashboardWidget], connector: ScriptedDatabaseConnector = ScriptedDatabaseConnector()
) async throws -> (DashboardModel, WorkspaceModel) {
    let workspace = WorkspaceModel(connections: [sample, production], connector: connector)
    let store = InMemoryDashboards()
    let dashboard = Dashboard(title: "Ops", widgets: widgets)
    try await store.save(dashboard, id: "ops")
    let model = DashboardModel(
        id: "ops", dashboard: dashboard, workspace: workspace, library: DashboardLibrary(store: store),
        clock: TestClock(), now: { Date(timeIntervalSince1970: 1_800_000_000) })
    return (model, workspace)
}

@MainActor
@Test(
    "the dashboard bar's Edit, Add Widget and Done switch editing and open the builder", .spec("DSH-06"),
    .timeLimit(.minutes(3)))
func dashboardBarEditing() async throws {
    let (model, workspace) = try await dashboard([widget("a")])
    let view = await hostView(DashboardView(model: model, workspace: workspace), size: size, appearance: .light)
    press(AXID.Dashboard.edit, in: view)
    #expect(model.isEditing)
    await settle(view)
    let before = openWindows()
    press(AXID.Dashboard.addWidget, in: view)
    #expect(model.builder?.draft.isNew == true)
    let title = "Draft \(UUID().uuidString.prefix(8))"
    model.builder?.draft.title = title
    await settle(view)
    // The builder opens as a sheet over the dashboard; Cancel there closes it without a widget.
    let sheet = try #require(presented(containing: AXID.Dashboard.Editor.cancel, showing: title, since: before))
    press(AXID.Dashboard.Editor.cancel, in: sheet)
    #expect(model.builder == nil && model.dashboard.widgets.count == 1)
    await settle(view)
    press(AXID.Dashboard.edit, in: view)  // Done
    #expect(!model.isEditing)
}

@MainActor
@Test("a note added in the builder sheet lands on the dashboard", .spec("DSH-06"), .timeLimit(.minutes(3)))
func builderSheetAddsANote() async throws {
    let (model, workspace) = try await dashboard([])
    model.beginAddingWidget()
    let builder = try #require(model.builder)
    builder.type = .text
    let title = "Read me \(UUID().uuidString.prefix(8))"
    builder.draft.title = title
    builder.draft.text = "**Paid** orders only"
    let before = openWindows()
    let view = await hostView(DashboardView(model: model, workspace: workspace), size: size, appearance: .light)
    let sheet = try #require(presented(containing: AXID.Dashboard.Editor.save, showing: title, since: before))
    press(AXID.Dashboard.Editor.save, in: sheet)
    try await waitUntil { model.builder == nil && model.dashboard.widgets.count == 1 }
    #expect(model.dashboard.widgets.first?.title == title)
    await settle(view)
}

@MainActor
@Test("Refresh runs every widget again and Cancel stops them", .spec("DSH-04"), .timeLimit(.minutes(3)))
func dashboardRefreshAndCancel() async throws {
    let connector = ScriptedDatabaseConnector()
    let (model, workspace) = try await dashboard(
        [widget("a", query: "db.orders.find().limit(1)")], connector: connector)
    let view = await hostView(DashboardView(model: model, workspace: workspace), size: size, appearance: .light)
    connector.holdNextFind()
    press(AXID.Dashboard.refresh, in: view)
    #expect(model.isRunning)
    await yieldUntil { connector.isHoldingFind }
    await settle(view)
    press(AXID.Dashboard.cancel, in: view)
    #expect(!model.isRunning)
    connector.releaseFind()
}

@MainActor
@Test(
    "in edit mode each widget moves, opens in the builder and is removed by its own controls", .spec("DSH-06"),
    .timeLimit(.minutes(3)))
func widgetEditControls() async throws {
    let (model, workspace) = try await dashboard([widget("a"), widget("b"), widget("c")])
    model.isEditing = true
    let view = await hostView(DashboardView(model: model, workspace: workspace), size: size, appearance: .light)
    press(AXID.Dashboard.widgetMove("a", "later"), in: view)
    #expect(model.dashboard.widgets.map(\.id) == ["b", "a", "c"])
    await settle(view)
    press(AXID.Dashboard.widgetMove("c", "earlier"), in: view)
    #expect(model.dashboard.widgets.map(\.id) == ["b", "c", "a"])
    await settle(view)
    press(AXID.Dashboard.widgetEdit("c"), in: view)
    #expect(model.builder?.draft.id == "c")
    model.cancelDraft()
    await settle(view)
    press(AXID.Dashboard.widgetRemove("b"), in: view)
    #expect(model.dashboard.widgets.map(\.id) == ["c", "a"])
}

@MainActor
@Test("a widget's context menu edits, refreshes, moves and removes it", .spec("DSH-06"), .timeLimit(.minutes(3)))
func widgetContextMenu() async throws {
    let connector = ScriptedDatabaseConnector()
    let (model, workspace) = try await dashboard([widget("a"), widget("b")], connector: connector)
    await model.runAndWait()
    let view = await hostView(DashboardView(model: model, workspace: workspace), size: size, appearance: .light)
    let menu = contextMenu(on: AXID.Dashboard.widget("a"), in: view)
    #expect(titles(of: menu) == ["Edit Widget…", "Refresh Widget", "Move Earlier", "Move Later", "Remove Widget"])
    choose("Edit Widget…", in: menu)
    #expect(model.builder?.draft.id == "a")
    model.cancelDraft()
    let counted = connector.calls.counts.count
    choose("Refresh Widget", in: menu)
    await yieldUntil { connector.calls.counts.count != counted }
    await model.settled()
    choose("Move Later", in: menu)
    #expect(model.dashboard.widgets.map(\.id) == ["b", "a"])
    choose("Move Earlier", in: menu)
    #expect(model.dashboard.widgets.map(\.id) == ["a", "b"])
    choose("Remove Widget", in: menu)
    #expect(model.dashboard.widgets.map(\.id) == ["b"])
}

/// Dashboards only read, so widgets on production connections run like any other (2026-10-05: clicking "Run on …"
/// after every launch got in the way).
@MainActor
@Test("a widget on production runs right away, with no Run on … step", .spec("DSH-05"), .timeLimit(.minutes(3)))
func productionWidgetRunsAtOnce() async throws {
    let (model, workspace) = try await dashboard([widget("p", connection: "Prod")])
    await model.runAndWait()
    let widget = try #require(model.dashboard.widgets.first)
    guard case .loaded = model.state(of: widget) else {
        Issue.record("not loaded: \(model.state(of: widget))")
        return
    }
    let view = await hostView(DashboardView(model: model, workspace: workspace), size: size, appearance: .light)
    #expect(!shows("Run on Prod", in: view))
}

@MainActor
@Test(
    "a widget whose query failed says why, and Try Again loads its number", .spec("DSH-04"), .timeLimit(.minutes(3)))
func failedWidgetTryAgain() async throws {
    let connector = ScriptedDatabaseConnector()
    let (model, workspace) = try await dashboard([widget("a"), widget("b")], connector: connector)
    connector.failCount(
        with: Problem(title: "Not authorized", message: "count denied", recoverySuggestion: "Ask for the read role."))
    await model.runAndWait()
    let view = await hostView(DashboardView(model: model, workspace: workspace), size: size, appearance: .light)
    #expect(shows("Not authorized", in: view))
    #expect(shows("count denied Ask for the read role.", in: view))

    connector.failCount(with: nil)
    press(AXID.Dashboard.retry("a"), in: view)
    let first = try #require(model.dashboard.widgets.first)
    try await waitUntil { if case .loaded = model.state(of: first) { true } else { false } }
    // Only the widget whose button was pressed ran again.
    let second = try #require(model.dashboard.widgets.last)
    guard case .failed = model.state(of: second) else {
        Issue.record("the other widget ran too: \(model.state(of: second))")
        return
    }
}

@MainActor
@Test(
    "a widget whose query a dashboard can't run offers Edit Widget…, which opens it in the builder",
    .spec("DSH-02", "DSH-06"), .timeLimit(.minutes(3)))
func refusedWidgetOpensTheBuilder() async throws {
    let (model, workspace) = try await dashboard([widget("a", query: "db.orders.deleteMany({})")])
    await model.runAndWait()
    let refused = try #require(model.dashboard.widgets.first)
    guard case .refused = model.state(of: refused) else {
        Issue.record("not refused: \(model.state(of: refused))")
        return
    }
    let view = await hostView(DashboardView(model: model, workspace: workspace), size: size, appearance: .light)
    #expect(hostedElement(AXID.Dashboard.retry("a"), in: view) == nil)  // it would only be refused again
    press(AXID.Dashboard.fixWidget("a"), in: view)
    #expect(model.builder?.draft.id == "a")
    model.cancelDraft()
}

@MainActor
@Test(
    "a dashboard that couldn't be opened offers Try Again, which opens it once it's readable", .spec("DSH-01"),
    .timeLimit(.minutes(3)))
func dashboardTryAgain() async throws {
    let workspace = WorkspaceModel(connections: [sample], connector: ScriptedDatabaseConnector())
    let store = InMemoryDashboards()
    let dashboards = DashboardsModel(workspace: workspace, library: DashboardLibrary(store: store), clock: TestClock())
    workspace.selection = .dashboard("later")
    await dashboards.openSelection()
    #expect(dashboards.openProblem != nil)
    let view = await hostView(
        DashboardDetail(dashboards: dashboards, workspace: workspace), size: CGSize(width: 600, height: 300),
        appearance: .light)
    try await store.save(Dashboard(title: "Later"), id: "later")
    press(label: "Try Again", in: view)
    try await waitUntil { dashboards.current?.dashboard.title == "Later" }
}

@MainActor
@Test(
    "the Dashboard menu makes a dashboard and switches editing on the open one", .spec("DSH-06"),
    .timeLimit(.minutes(3)))
func dashboardMenuCommands() async throws {
    let workspace = WorkspaceModel(connections: [sample], connector: ScriptedDatabaseConnector())
    let dashboards = DashboardsModel(
        workspace: workspace, library: DashboardLibrary(store: InMemoryDashboards()), clock: TestClock())
    var shown = 0
    let menu = await contextMenu(with: DashboardCommands(dashboards: dashboards) { shown += 1 })
    choose("New Dashboard", in: menu)
    #expect(shown == 1)  // the main window comes forward to show it
    try await waitUntil { dashboards.current?.isEditing == true }
    let open = await contextMenu(with: DashboardCommands(dashboards: dashboards) { shown += 1 })
    #expect(titles(of: open).contains("Done Editing"))
    choose("Done Editing", in: open)
    #expect(dashboards.current?.isEditing == false)
    // Commands that show something on the main window bring it back, in case it was closed.
    #expect(shown == 2)
    let again = await contextMenu(with: DashboardCommands(dashboards: dashboards) { shown += 1 })
    choose("Add Widget…", in: again)
    #expect(shown == 3 && dashboards.current?.builder != nil)
    dashboards.current?.builder = nil
    let folder = await contextMenu(with: DashboardCommands(dashboards: dashboards) { shown += 1 })
    choose("Open Dashboards Folder…", in: folder)
    #expect(shown == 4 && dashboards.isChoosingFolder)
}
