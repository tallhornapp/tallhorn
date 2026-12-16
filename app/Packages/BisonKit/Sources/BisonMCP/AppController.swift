import BSONCore
import BisonDomain
import Foundation

/// Which view `open_collection` shows.
/// The sections a collection has in Bison's sidebar; agents can open exactly these.
public enum CollectionView: String, Sendable, Hashable, CaseIterable {
    case documents, aggregation, indexes
}

/// A query an app-control tool puts in a tab.
public enum AppQuery: Sendable, Hashable {
    case find(FindQuery)
    case pipeline([BSONDocument])
}

/// Where the app opened something. Handles only, never documents.
public struct TabHandle: Sendable, Hashable {
    public var tabID: String
    public var windowID: String
    /// Whether Bison actually came to the front (activation is best effort, MCP-38).
    public var activated: Bool

    public init(tabID: String, windowID: String, activated: Bool) {
        self.tabID = tabID
        self.windowID = windowID
        self.activated = activated
    }
}

/// `open_connection`'s outcome.
public struct OpenConnectionOutcome: Sendable, Hashable {
    public var windowID: String
    public var connected: Bool
    public var activated: Bool

    public init(windowID: String, connected: Bool, activated: Bool) {
        self.windowID = windowID
        self.connected = connected
        self.activated = activated
    }
}

/// `show_query`'s outcome: what ran and how it went, never the documents.
public struct ShowQueryOutcome: Sendable, Hashable {
    public var tab: TabHandle
    public var executed: Bool
    /// Matching documents (bucketed before it reaches a Show-in-app agent).
    public var count: Int64?
    public var duration: Duration?
    /// One line, e.g. `IXSCAN {status: 1, createdAt: -1}`.
    public var planSummary: String?

    public init(
        tab: TabHandle, executed: Bool, count: Int64? = nil, duration: Duration? = nil, planSummary: String? = nil
    ) {
        self.tab = tab
        self.executed = executed
        self.count = count
        self.duration = duration
        self.planSummary = planSummary
    }
}

/// `show_document`'s outcome.
public struct ShowDocumentOutcome: Sendable, Hashable {
    public var tab: TabHandle
    public var found: Bool

    public init(tab: TabHandle, found: Bool) {
        self.tab = tab
        self.found = found
    }
}

/// `show_explain`'s outcome.
public struct ShowExplainOutcome: Sendable, Hashable {
    public var tab: TabHandle
    public var summary: String?

    public init(tab: TabHandle, summary: String?) {
        self.tab = tab
        self.summary = summary
    }
}

/// One open tab.
public struct AppTab: Sendable, Hashable {
    public var id: String
    public var windowID: String
    public var connectionID: String
    public var namespace: MongoNamespace?
    /// `documents`, `aggregation`, `schema`, `indexes`, `explain`, `document`, …
    public var kind: String
    public var title: String
    public var isActive: Bool
    /// The user has work in the tab that closing it would lose: an editor or form with changes, or a write waiting
    /// for their confirmation. Never sent to agents; `close_tab` asks the user first.
    public var hasUnsavedChanges: Bool

    public init(
        id: String, windowID: String, connectionID: String, namespace: MongoNamespace? = nil, kind: String,
        title: String, isActive: Bool = false, hasUnsavedChanges: Bool = false
    ) {
        self.id = id
        self.windowID = windowID
        self.connectionID = connectionID
        self.namespace = namespace
        self.kind = kind
        self.title = title
        self.isActive = isActive
        self.hasUnsavedChanges = hasUnsavedChanges
    }
}

/// What the user is looking at (`get_current_selection`).
public struct AppSelection: Sendable, Hashable {
    public var connectionID: String
    public var namespace: MongoNamespace?
    /// The query bar's text as the user typed it.
    public var queryText: String?
    public var selectedIDs: [BSONValue]
    /// The selected documents. The tool returns them only at Read+ with "Share selected documents" on.
    public var documents: [BSONDocument]

    public init(
        connectionID: String, namespace: MongoNamespace? = nil, queryText: String? = nil,
        selectedIDs: [BSONValue] = [], documents: [BSONDocument] = []
    ) {
        self.connectionID = connectionID
        self.namespace = namespace
        self.queryText = queryText
        self.selectedIDs = selectedIDs
        self.documents = documents
    }
}

/// Why the app couldn't do what an app-control tool asked.
public enum AppControlError: Error, Sendable, Hashable {
    /// The app can't show anything right now (no window can open, the app is quitting…).
    case unavailable(String)
    /// The tab, document or connection doesn't exist.
    case notFound(String)
    /// The user declined (for example closing a tab with unsaved edits).
    case rejectedByUser(String)
    /// The query or connection failed; the message is shown to the agent after scrubbing.
    case failed(String)
}

/// Text for agents stays English: it's MCP output, and the audit log stores it. Bison's own messages (a problem's
/// title, a parser error) are written for the user in their language, so they reach agents only when Bison runs in
/// English; otherwise the agent gets an English stand-in and the user reads the real message in Bison.
public enum AgentFacingText {
    /// Whether Bison's strings are English for this user.
    public static var isEnglishUI: Bool { Bundle.main.preferredLocalizations.first?.hasPrefix("en") ?? true }

    /// `localized` when Bison runs in English, otherwise `english`.
    public static func choose(_ localized: String, otherwise english: String, englishUI: Bool = isEnglishUI)
        -> String
    {
        englishUI ? localized : english
    }
}

/// What opening the Query Builder did (QRY-09 for agents).
public struct QueryBuilderOutcome: Sendable, Hashable {
    public var executed: Bool
    /// Results shown in Bison: documents, values, or the count itself (bucketed before a Show-in-app agent sees it).
    public var count: Int64?
    public var duration: Duration?
    public var activated: Bool

    public init(executed: Bool, count: Int64? = nil, duration: Duration? = nil, activated: Bool = false) {
        self.executed = executed
        self.count = count
        self.duration = duration
        self.activated = activated
    }
}

/// A dashboard as agents see it (DSH-07): its settings and widgets, with each widget's alias resolved on this Mac.
public struct AppDashboard: Sendable, Hashable {
    public struct Widget: Sendable, Hashable {
        public var widget: DashboardWidget
        /// The local connection the widget's alias resolves to; nil when it doesn't resolve (or for text).
        public var connectionID: String?

        public init(_ widget: DashboardWidget, connectionID: String? = nil) {
            self.widget = widget
            self.connectionID = connectionID
        }
    }

    public var id: String
    public var title: String
    public var refresh: Dashboard.Refresh
    public var widgets: [Widget]

    public init(id: String, title: String, refresh: Dashboard.Refresh = .off, widgets: [Widget]) {
        self.id = id
        self.title = title
        self.refresh = refresh
        self.widgets = widgets
    }
}

/// What creating or changing a dashboard for an agent did.
public struct DashboardOutcome: Sendable, Hashable {
    public var dashboardID: String
    public var created: Bool
    public var activated: Bool

    public init(dashboardID: String, created: Bool, activated: Bool) {
        self.dashboardID = dashboardID
        self.created = created
        self.activated = activated
    }
}

/// What adding or changing a widget for an agent did.
public struct DashboardWidgetOutcome: Sendable, Hashable {
    public var dashboardID: String
    public var widgetID: String
    /// Whether a new dashboard was made for it.
    public var created: Bool
    public var activated: Bool

    public init(dashboardID: String, widgetID: String, created: Bool, activated: Bool) {
        self.dashboardID = dashboardID
        self.widgetID = widgetID
        self.created = created
        self.activated = activated
    }
}

/// The app's windows and tabs, driven by agents (SPEC §6.4 app-control tools). Implemented on the
/// MainActor side of the app (`WorkspaceRouter`); `activate` has already been throttled.
///
/// Implementations return handles and summaries, never documents, except `currentSelection`,
/// whose documents the tool filters by level and settings.
public protocol AppController: Sendable {
    func openConnection(_ connectionID: String, activate: Bool) async throws(AppControlError) -> OpenConnectionOutcome
    func openCollection(
        _ connectionID: String, namespace: MongoNamespace, view: CollectionView, activate: Bool
    ) async throws(AppControlError) -> TabHandle
    func showQuery(
        _ connectionID: String, namespace: MongoNamespace, query: AppQuery, execute: Bool, activate: Bool
    ) async throws(AppControlError) -> ShowQueryOutcome
    func showDocument(
        _ connectionID: String, namespace: MongoNamespace, id: BSONValue, activate: Bool
    ) async throws(AppControlError) -> ShowDocumentOutcome
    func showExplain(
        _ connectionID: String, namespace: MongoNamespace, query: AppQuery, activate: Bool
    ) async throws(AppControlError) -> ShowExplainOutcome
    func openPipelineInBuilder(
        _ connectionID: String, namespace: MongoNamespace, pipeline: [BSONDocument], activate: Bool
    ) async throws(AppControlError) -> TabHandle
    func openTabs() async -> [AppTab]
    func focusTab(_ tabID: String) async throws(AppControlError)
    /// Closes a tab. A tab with unsaved work (`AppTab.hasUnsavedChanges`) is closed only with
    /// `discardingUnsavedChanges`, which the policy passes after the user approved exactly that; otherwise, and when
    /// the user started work after approving, it's refused with `.unavailable`.
    func closeTab(_ tabID: String, discardingUnsavedChanges: Bool) async throws(AppControlError)
    func currentSelection() async -> AppSelection?
    /// Shows `text` in the Query Builder on `connectionID`/`database`/`collection`, runs it when `run` is true.
    /// `savedQueryID` marks it as that saved query (so Save updates it). Results stay in Bison.
    func openQueryBuilder(
        _ connectionID: String, database: String, collection: String?, text: String, savedQueryID: UUID?, run: Bool,
        activate: Bool
    ) async throws(AppControlError) -> QueryBuilderOutcome
    /// The dashboards in the user's folder (DSH-07), as the policy checks them. Reading them opens, reloads and runs
    /// none, so nothing runs before the policy has checked it.
    func dashboards() async -> [AppDashboard]
    /// Shows `dashboard`, the dashboard as the policy checked it (DSH-07). Its widgets run in Bison (production ones
    /// wait for the user) only while what Bison would show is that dashboard: the same widgets, running on the same
    /// connections. Otherwise it's refused with `.unavailable`, and nothing opens or runs. Returns whether Bison was
    /// brought forward.
    func openDashboard(_ dashboard: AppDashboard, activate: Bool) async throws(AppControlError) -> Bool
    /// Creates a dashboard (`dashboard` nil) or changes `dashboard`'s title and refresh, and shows it (refused like
    /// `openDashboard` when it isn't the checked dashboard any more).
    func saveDashboard(_ dashboard: AppDashboard?, title: String?, refresh: Dashboard.Refresh?, activate: Bool)
        async throws(AppControlError) -> DashboardOutcome
    /// Adds `widget` to `dashboard` (refused like `openDashboard` when it isn't the checked dashboard any more) or to
    /// a new dashboard titled `newTitle`, or replaces the widget with the same id, and moves it to `position` when
    /// given. Agents never change which connection a name means on this Mac (DSH-02): the widget is saved, and runs,
    /// only if its name means `connectionID` (when nil, the connection the checked widget runs on) at that moment;
    /// otherwise `.unavailable`.
    func saveDashboardWidget(
        _ widget: DashboardWidget, connectionID: String?, to dashboard: AppDashboard?, newTitle: String?,
        position: Int?, activate: Bool
    ) async throws(AppControlError) -> DashboardWidgetOutcome
    /// Removes a widget from `dashboard` (refused like `openDashboard` when it isn't the checked dashboard any more);
    /// the user can undo it in Bison.
    func removeDashboardWidget(_ widgetID: String, from dashboard: AppDashboard, activate: Bool)
        async throws(AppControlError) -> Bool
    /// Moves the dashboard's file to the Trash.
    func deleteDashboard(_ id: String) async throws(AppControlError)
}
