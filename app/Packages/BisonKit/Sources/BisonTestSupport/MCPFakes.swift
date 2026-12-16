import BSONCore
import BisonDomain
import BisonMCP
import Foundation
import Synchronization

/// An in-memory `ConnectionDirectory`: connections and settings are plain values tests change at
/// will; clients come from a `DatabaseConnector` (usually `ScriptedDatabaseConnector`).
public final class InMemoryConnectionDirectory: ConnectionDirectory, Sendable {
    private struct State {
        var connections: [AgentConnection]
        var settings: AgentSettings
        var clients: [String: any DatabaseClient] = [:]
        var connectCalls: [String] = []
        var connectInitiators: [ConnectInitiator] = []
    }

    private let state: Mutex<State>
    private let connector: any DatabaseConnector

    public init(
        connections: [AgentConnection] = [], settings: AgentSettings = AgentSettings(agentsEnabled: true),
        connector: any DatabaseConnector = ScriptedDatabaseConnector()
    ) {
        self.state = Mutex(State(connections: connections, settings: settings))
        self.connector = connector
    }

    public func connections() async -> [AgentConnection] { state.withLock { $0.connections } }

    public func settings() async -> AgentSettings { state.withLock { $0.settings } }

    public func client(for connectionID: String) async throws -> any DatabaseClient {
        let initiator = ConnectInitiator.current
        let (existing, connection) = state.withLock { state in
            state.connectCalls.append(connectionID)
            state.connectInitiators.append(initiator)
            return (state.clients[connectionID], state.connections.first { $0.id == connectionID })
        }
        if let existing { return existing }
        let profile = ConnectionProfile(name: connection?.name ?? connectionID, uri: "mongodb://in-memory")
        let client = try await connector.connect(to: profile)
        state.withLock { $0.clients[connectionID] = client }
        return client
    }

    /// Replaces a client (for example with one that fails or supports upsert).
    public func setClient(_ client: any DatabaseClient, for connectionID: String) {
        state.withLock { $0.clients[connectionID] = client }
    }

    public func update(_ body: (inout AgentSettings) -> Void) {
        state.withLock { body(&$0.settings) }
    }

    public func setConnections(_ connections: [AgentConnection]) {
        state.withLock { $0.connections = connections }
    }

    /// Connection ids `client(for:)` was asked for, in order.
    public var connectCalls: [String] { state.withLock { $0.connectCalls } }
    /// Who each `client(for:)` ran on behalf of (`ConnectInitiator.current`), in order: whom its connect was for.
    public var connectInitiators: [ConnectInitiator] { state.withLock { $0.connectInitiators } }
}

/// A recording `AppController` with scriptable outcomes.
public final class FakeAppController: AppController, Sendable {
    public struct Call: Sendable, Hashable {
        public var name: String
        public var connectionID: String?
        public var namespace: MongoNamespace?
        public var activate: Bool?
        public var execute: Bool?
        public var query: AppQuery?
        public var text: String?
    }

    private struct State {
        var calls: [Call] = []
        var tabs: [AppTab] = []
        var selection: AppSelection?
        var failure: AppControlError?
        var nextTab = 1
        var count: Int64? = 42
        var activates = true
        var dashboards: [AppDashboard] = []
        var addedWidgets: [DashboardWidget] = []
        var hiddenLookups = 0
        var initiators: [String: [ConnectInitiator]] = [:]
        /// Dashboards that replace `dashboards` after the next lookup.
        var pendingChange: [AppDashboard]?
    }

    private let state = Mutex(State())

    /// Notes whom the current call runs for (`ConnectInitiator.current`): whom anything it connected would be for.
    private func note(_ method: String) {
        let initiator = ConnectInitiator.current
        state.withLock { $0.initiators[method, default: []].append(initiator) }
    }

    public init(tabs: [AppTab] = [], selection: AppSelection? = nil) {
        state.withLock {
            $0.tabs = tabs
            $0.selection = selection
        }
    }

    public var calls: [Call] { state.withLock { $0.calls } }
    public var tabs: [AppTab] { state.withLock { $0.tabs } }
    public var addedWidgets: [DashboardWidget] { state.withLock { $0.addedWidgets } }
    public func setDashboards(_ dashboards: [AppDashboard]) { state.withLock { $0.dashboards = dashboards } }
    /// The next `count` calls to `dashboards()` list none, as before a synced file arrives; the other calls see them.
    public func hideDashboards(fromLookups count: Int) { state.withLock { $0.hiddenLookups = count } }
    /// After the next call to `dashboards()` the dashboards become `dashboards`, as when a file changes on disk (a git
    /// pull) between a policy's lookup and its tool.
    public func changeDashboardsAfterNextLookup(to dashboards: [AppDashboard]) {
        state.withLock { $0.pendingChange = dashboards }
    }

    /// Every call throws this until cleared.
    public func fail(with error: AppControlError?) { state.withLock { $0.failure = error } }
    public func setSelection(_ selection: AppSelection?) { state.withLock { $0.selection = selection } }
    public func setCount(_ count: Int64?) { state.withLock { $0.count = count } }
    /// Whether activation "works" (the OS may refuse it).
    public func setActivationSucceeds(_ succeeds: Bool) { state.withLock { $0.activates = succeeds } }

    private func record(_ call: Call) throws(AppControlError) -> (tab: TabHandle, count: Int64?) {
        let result = state.withLock { state -> Result<(TabHandle, Int64?), AppControlError> in
            state.calls.append(call)
            if let failure = state.failure { return .failure(failure) }
            let id = "t_\(state.nextTab)"
            state.nextTab += 1
            if let connection = call.connectionID, call.name != "openConnection" {
                state.tabs.append(
                    AppTab(
                        id: id, windowID: "w_1", connectionID: connection, namespace: call.namespace, kind: call.name,
                        title: call.namespace?.collection ?? connection, isActive: true))
            }
            return .success(
                (
                    TabHandle(tabID: id, windowID: "w_1", activated: call.activate == true && state.activates),
                    state.count
                ))
        }
        return try result.get()
    }

    public func openConnection(_ connectionID: String, activate: Bool) async throws(AppControlError)
        -> OpenConnectionOutcome
    {
        note("openConnection")
        let tab = try record(Call(name: "openConnection", connectionID: connectionID, activate: activate)).tab
        return OpenConnectionOutcome(windowID: tab.windowID, connected: true, activated: tab.activated)
    }

    public func openCollection(
        _ connectionID: String, namespace: MongoNamespace, view: CollectionView, activate: Bool
    ) async throws(AppControlError) -> TabHandle {
        note("openCollection")
        return try record(
            Call(name: "openCollection", connectionID: connectionID, namespace: namespace, activate: activate)
        ).tab
    }

    public func showQuery(
        _ connectionID: String, namespace: MongoNamespace, query: AppQuery, execute: Bool, activate: Bool
    ) async throws(AppControlError) -> ShowQueryOutcome {
        note("showQuery")
        let (tab, count) = try record(
            Call(
                name: "showQuery", connectionID: connectionID, namespace: namespace, activate: activate,
                execute: execute, query: query))
        return ShowQueryOutcome(
            tab: tab, executed: execute, count: execute ? count : nil, duration: execute ? .milliseconds(48) : nil,
            planSummary: execute ? "IXSCAN {status: 1}" : nil)
    }

    public func dashboards() async -> [AppDashboard] {
        note("dashboards")
        return state.withLock { state in
            let listed: [AppDashboard]
            if state.hiddenLookups > 0 {
                state.hiddenLookups -= 1
                listed = []
            } else {
                listed = state.dashboards
            }
            if let change = state.pendingChange {
                state.dashboards = change
                state.pendingChange = nil
            }
            return listed
        }
    }

    public func openDashboard(_ dashboard: AppDashboard, activate: Bool) async throws(AppControlError) -> Bool {
        note("openDashboard")
        try dashboardIndex(checked: dashboard)
        return try record(Call(name: "openDashboard", activate: activate, text: dashboard.id)).tab.activated
    }

    public func saveDashboard(_ dashboard: AppDashboard?, title: String?, refresh: Dashboard.Refresh?, activate: Bool)
        async throws(AppControlError) -> DashboardOutcome
    {
        note("saveDashboard")
        let index = try dashboard.map { checked throws(AppControlError) in try dashboardIndex(checked: checked) }
        let tab = try record(Call(name: "saveDashboard", activate: activate, text: dashboard?.id ?? title)).tab
        let dashboardID: String
        if let dashboard, let index {
            state.withLock { state in
                if let title { state.dashboards[index].title = title }
                if let refresh { state.dashboards[index].refresh = refresh }
            }
            dashboardID = dashboard.id
        } else {
            dashboardID = title ?? "New Dashboard"
            state.withLock {
                $0.dashboards.append(
                    AppDashboard(id: dashboardID, title: dashboardID, refresh: refresh ?? .off, widgets: []))
            }
        }
        return DashboardOutcome(dashboardID: dashboardID, created: dashboard == nil, activated: tab.activated)
    }

    public func saveDashboardWidget(
        _ widget: DashboardWidget, connectionID: String?, to dashboard: AppDashboard?, newTitle: String?,
        position: Int?, activate: Bool
    ) async throws(AppControlError) -> DashboardWidgetOutcome {
        note("saveDashboardWidget")
        let checkedIndex = try dashboard.map { checked throws(AppControlError) in try dashboardIndex(checked: checked) }
        // Like the app: a widget names its connection by name, which must already mean that connection (DSH-02).
        if let connectionID, let name = widget.source?.connection {
            let others = state.withLock { state in
                state.dashboards.flatMap { other in
                    other.widgets.filter { other.id != dashboard?.id || $0.widget.id != widget.id }
                }
            }
            if others.contains(where: { $0.widget.source?.connection == name && $0.connectionID != connectionID }) {
                throw .unavailable(DashboardRefusal.nameMeansAnotherConnection(name))
            }
        }
        let tab = try record(
            Call(
                name: "saveDashboardWidget", connectionID: connectionID, activate: activate,
                text: dashboard?.id ?? newTitle)
        ).tab
        let index: Int
        if let checkedIndex {
            index = checkedIndex
        } else {
            index = state.withLock {
                $0.dashboards.append(AppDashboard(id: newTitle ?? "New Dashboard", title: newTitle ?? "", widgets: []))
                return $0.dashboards.count - 1
            }
        }
        let id = state.withLock { state -> String in
            var widgets = state.dashboards[index].widgets
            if let existing = widgets.firstIndex(where: { $0.widget.id == widget.id }) {
                // Like the app: without a new connection the widget's name means what it meant.
                widgets[existing] = AppDashboard.Widget(
                    widget, connectionID: connectionID ?? widgets[existing].connectionID)
            } else {
                widgets.append(AppDashboard.Widget(widget, connectionID: connectionID))
            }
            if let position, let current = widgets.firstIndex(where: { $0.widget.id == widget.id }) {
                let moved = widgets.remove(at: current)
                widgets.insert(moved, at: min(max(position, 0), widgets.count))
            }
            state.dashboards[index].widgets = widgets
            state.addedWidgets.append(widget)
            return state.dashboards[index].id
        }
        return DashboardWidgetOutcome(
            dashboardID: id, widgetID: widget.id, created: dashboard == nil, activated: tab.activated)
    }

    public func removeDashboardWidget(_ widgetID: String, from dashboard: AppDashboard, activate: Bool)
        async throws(AppControlError) -> Bool
    {
        note("removeDashboardWidget")
        let index = try dashboardIndex(checked: dashboard)
        let tab = try record(Call(name: "removeDashboardWidget", activate: activate, text: widgetID)).tab
        let removed = state.withLock { state in
            let before = state.dashboards[index].widgets.count
            state.dashboards[index].widgets.removeAll { $0.widget.id == widgetID }
            return before != state.dashboards[index].widgets.count
        }
        guard removed else { throw .notFound("No widget “\(widgetID)”.") }
        return tab.activated
    }

    public func deleteDashboard(_ id: String) async throws(AppControlError) {
        note("deleteDashboard")
        let index = try dashboardIndex(id)
        _ = try record(Call(name: "deleteDashboard", text: id))
        state.withLock { _ = $0.dashboards.remove(at: index) }
    }

    @discardableResult
    private func dashboardIndex(_ id: String) throws(AppControlError) -> Int {
        guard let index = state.withLock({ $0.dashboards.firstIndex { $0.id == id } }) else {
            throw .notFound("No dashboard “\(id)”.")
        }
        return index
    }

    /// Like the app: a dashboard is shown or changed only while its widgets (and the connections they run on) are the
    /// ones the policy checked.
    @discardableResult
    private func dashboardIndex(checked: AppDashboard) throws(AppControlError) -> Int {
        let index = try dashboardIndex(checked.id)
        guard state.withLock({ $0.dashboards[index].widgets }) == checked.widgets else {
            throw .unavailable("The dashboard changed since this call was checked.")
        }
        return index
    }

    public func openQueryBuilder(
        _ connectionID: String, database: String, collection: String?, text: String, savedQueryID: UUID?, run: Bool,
        activate: Bool
    ) async throws(AppControlError) -> QueryBuilderOutcome {
        note("openQueryBuilder")
        let namespace = collection.map { MongoNamespace(database: database, collection: $0) }
        let (tab, count) = try record(
            Call(
                name: "openQueryBuilder", connectionID: connectionID, namespace: namespace, activate: activate,
                execute: run, text: text))
        return QueryBuilderOutcome(
            executed: run, count: run ? count : nil, duration: run ? .milliseconds(12) : nil, activated: tab.activated)
    }

    public func showDocument(
        _ connectionID: String, namespace: MongoNamespace, id: BSONValue, activate: Bool
    ) async throws(AppControlError) -> ShowDocumentOutcome {
        note("showDocument")
        let tab = try record(
            Call(name: "showDocument", connectionID: connectionID, namespace: namespace, activate: activate)
        ).tab
        return ShowDocumentOutcome(tab: tab, found: id != .null)
    }

    public func showExplain(
        _ connectionID: String, namespace: MongoNamespace, query: AppQuery, activate: Bool
    ) async throws(AppControlError) -> ShowExplainOutcome {
        note("showExplain")
        let tab = try record(
            Call(
                name: "showExplain", connectionID: connectionID, namespace: namespace, activate: activate, query: query)
        ).tab
        return ShowExplainOutcome(tab: tab, summary: "COLLSCAN")
    }

    public func openPipelineInBuilder(
        _ connectionID: String, namespace: MongoNamespace, pipeline: [BSONDocument], activate: Bool
    ) async throws(AppControlError) -> TabHandle {
        note("openPipelineInBuilder")
        return try record(
            Call(
                name: "openPipelineInBuilder", connectionID: connectionID, namespace: namespace, activate: activate,
                query: .pipeline(pipeline))
        ).tab
    }

    public func openTabs() async -> [AppTab] {
        note("openTabs")
        return state.withLock { $0.tabs }
    }

    /// Whom each call ran for (`ConnectInitiator.current`), by method (`openTabs`, `dashboards`, `focusTab`, …), in
    /// order.
    public var initiators: [String: [ConnectInitiator]] { state.withLock { $0.initiators } }

    public func focusTab(_ tabID: String) async throws(AppControlError) {
        note("focusTab")
        _ = try record(Call(name: "focusTab:\(tabID)"))
    }

    public func closeTab(_ tabID: String, discardingUnsavedChanges: Bool) async throws(AppControlError) {
        note("closeTab")
        // Like the app: a tab with unsaved work closes only when the user approved discarding it.
        let unsaved = state.withLock { $0.tabs.first { $0.id == tabID }?.hasUnsavedChanges ?? false }
        if unsaved, !discardingUnsavedChanges { throw .unavailable("The tab has unsaved changes.") }
        _ = try record(Call(name: "closeTab:\(tabID)"))
        state.withLock { $0.tabs.removeAll { $0.id == tabID } }
    }

    public func currentSelection() async -> AppSelection? {
        note("currentSelection")
        return state.withLock { $0.selection }
    }
}
