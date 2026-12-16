import BSONCore
import BisonDomain
import BisonMCP
import Foundation

/// Lets agents drive the app (SPEC §6.4 app-control tools) through the workspace: open connections and
/// collections, show a query or pipeline and its results, a document, an explain; list and focus tabs.
/// Agents get handles and summaries only — documents stay in Bison.
@MainActor
public final class WorkspaceAppDriver {
    private let workspace: WorkspaceModel
    /// Brings Bison forward (best effort, MCP-38); returns whether it did.
    private let activate: @MainActor () async -> Bool

    /// The Query Builder agents can fill in and run (nil when the app has none, e.g. in some tests).
    private let queryBuilder: QueryBuilderModel?
    /// An agent request is using the Query Builder.
    private var isQueryBuilderBusy = false
    /// The text this driver last put in the Query Builder: the same text there now is an agent's, not the user's.
    private var agentText: String?
    /// Whether Bison runs in English, so its problems' titles can reach agents as they are (`AgentFacingText`).
    var englishUI = AgentFacingText.isEnglishUI
    /// Dashboards agents can list, open and add to (nil when the app has none).
    private let dashboards: DashboardsModel?

    public init(
        workspace: WorkspaceModel, queryBuilder: QueryBuilderModel? = nil, dashboards: DashboardsModel? = nil,
        activate: @escaping @MainActor () async -> Bool = { false }
    ) {
        self.workspace = workspace
        self.queryBuilder = queryBuilder
        self.dashboards = dashboards
        self.activate = activate
    }

    private static let windowID = "main"

    private func connection(_ id: String) throws(AppControlError) -> UUID {
        guard let uuid = UUID(uuidString: id), workspace.node(uuid) != nil else {
            throw .notFound(
                "No connection with id \(id).")
        }
        return uuid
    }

    private func connected(_ id: String) async throws(AppControlError) -> UUID {
        let uuid = try connection(id)
        // An agent's connect never asks the user about an SSH server's key (CONN-16).
        await workspace.connect(uuid, initiator: .agent)
        if let node = workspace.node(uuid), case .failed(let problem) = node.state {
            // The SSH tunnel's problems name its server, user and files: agents get a sentence instead (MCP-36).
            throw .failed(
                node.agentFailureText
                    ?? forAgent(
                        problem.title, otherwise: "Tallhorn couldn't connect. The user can see why in Tallhorn."))
        }
        guard workspace.client(for: uuid) != nil else {
            throw .unavailable("Not connected.")
        }
        return uuid
    }

    /// What an agent's call puts in a collection's tab in place of what's there.
    private struct Replacing: OptionSet {
        let rawValue: Int
        /// The query bar's text (and so the query running there).
        static let query = Replacing(rawValue: 1 << 0)
        /// The aggregation builder's stages (and so the pipeline running there).
        static let pipeline = Replacing(rawValue: 1 << 1)
        /// The document editor.
        static let editor = Replacing(rawValue: 1 << 2)
    }

    /// Shows the collection in `section`. Refused when that would replace the user's work there (H7), or when opening
    /// it would make Bison forget a collection that holds some: every one it could put away does.
    private func openTab(
        _ id: UUID, _ namespace: MongoNamespace, section: CollectionSection, replacing: Replacing = []
    ) throws(AppControlError) -> WorkspaceTab {
        let kind = WorkspaceTab.Kind.collection(
            connection: id, database: namespace.database, collection: namespace.collection)
        if let open = workspace.tabs.first(where: { $0.kind == kind }) {
            try refuseIfUserIsWorking(in: open, replacing: replacing)
        } else if workspace.wouldExceedTabCap(opening: kind) {
            throw Self.noRoomForTab
        }
        workspace.selection = .collection(id, database: namespace.database, name: namespace.collection)
        guard let tab = workspace.activeTab, tab.kind == kind else { throw Self.noTab }
        workspace.setSection(section, for: tab.id)
        return workspace.activeTab ?? tab
    }

    private func refuseIfUserIsWorking(in tab: WorkspaceTab, replacing: Replacing) throws(AppControlError) {
        if replacing.contains(.query), workspace.hasUnrunQuery(inTab: tab.id) || workspace.isQueryBusy(inTab: tab.id) {
            throw .unavailable(
                "This collection's tab has query text the user hasn't run, a query or count still running, or a write "
                    + "waiting for the user's confirmation, so Tallhorn won't replace it. Try again once that's done.")
        }
        if replacing.contains(.pipeline),
            workspace.hasUnrunPipeline(inTab: tab.id) || workspace.isPipelineBusy(inTab: tab.id)
        {
            throw .unavailable(
                "This collection's Aggregation tab has pipeline stages the user hasn't run, a pipeline still running, "
                    + "or a write waiting for the user's confirmation, so Tallhorn won't replace them. Try again once "
                    + "that's done.")
        }
        if replacing.contains(.editor), let documents = workspace.documents(for: tab), Self.isUserWorking(in: documents)
        {
            throw Self.userIsWorking
        }
    }

    private static let noRoomForTab = AppControlError.unavailable(
        "Tallhorn keeps up to \(WorkspaceModel.maxTabs) collections open, and each one it could put away to open another "
            + "holds work the user hasn't saved. Try again after they finish, or use a collection that's already open "
            + "(list_open_tabs).")

    private func handle(_ tab: WorkspaceTab, activate wanted: Bool) async -> TabHandle {
        let activated = wanted ? await activate() : false
        return TabHandle(tabID: tab.id.uuidString, windowID: Self.windowID, activated: activated)
    }

    // MARK: Intents (see `WorkspaceAppController`)

    public func openConnection(_ connectionID: String, activate wanted: Bool) async throws(AppControlError)
        -> OpenConnectionOutcome
    {
        let id = try connection(connectionID)
        ConnectInitiator.$current.withValue(.agent) { workspace.selection = .connection(id) }
        await workspace.connect(id, initiator: .agent)
        let activated = wanted ? await activate() : false
        return OpenConnectionOutcome(
            windowID: Self.windowID, connected: workspace.node(id)?.state == .connected, activated: activated)
    }

    public func openCollection(
        _ connectionID: String, namespace: MongoNamespace, view: CollectionView, activate wanted: Bool
    ) async throws(AppControlError) -> TabHandle {
        let id = try await connected(connectionID)
        let section: CollectionSection =
            switch view {
            case .documents: .documents
            case .aggregation: .aggregation
            case .indexes: .indexes
            }
        let tab = try openTab(id, namespace, section: section)
        return await handle(tab, activate: wanted)
    }

    public func showQuery(
        _ connectionID: String, namespace: MongoNamespace, query: AppQuery, execute: Bool, activate wanted: Bool
    ) async throws(AppControlError) -> ShowQueryOutcome {
        let id = try await connected(connectionID)
        switch query {
        case .find(let find):
            let tab = try openTab(id, namespace, section: .documents, replacing: .query)
            guard let documents = workspace.documents(for: tab) else { throw Self.noTab }
            documents.draft = Self.draft(for: find)
            workspace.rememberAgentQuery(inTab: tab.id)
            guard execute else { return ShowQueryOutcome(tab: await handle(tab, activate: wanted), executed: false) }
            await documents.run()
            if case .failed(let problem) = documents.page {
                throw .failed(forAgent(problem.title, otherwise: Self.tabFailed))
            }
            var count = documents.lastPage.map { Int64($0.documents.count) }
            if documents.lastPage?.hasMore == true {
                await documents.count()
                count = documents.matchCount.value ?? count
            }
            let plan = await planSummary(documents.makeExplain(), .find(Self.findQuery(documents.applied)))
            return ShowQueryOutcome(
                tab: await handle(tab, activate: wanted), executed: true, count: count,
                duration: documents.lastPage?.duration, planSummary: plan)
        case .pipeline(let pipeline):
            let tab = try openTab(id, namespace, section: .aggregation, replacing: .pipeline)
            guard let aggregation = workspace.aggregation(for: tab) else { throw Self.noTab }
            _ = aggregation.open(pipelineText: Self.pipelineText(pipeline))
            workspace.rememberAgentPipeline(inTab: tab.id)
            guard execute else { return ShowQueryOutcome(tab: await handle(tab, activate: wanted), executed: false) }
            await aggregation.runFull()
            if case .failed(let problem) = aggregation.results {
                throw .failed(forAgent(problem.title, otherwise: Self.tabFailed))
            }
            let result = aggregation.results.value
            return ShowQueryOutcome(
                tab: await handle(tab, activate: wanted), executed: result != nil,
                count: result.map { Int64($0.documents.count) }, duration: result?.duration)
        }
    }

    /// Opens one document, read-only until the user unlocks it (SPEC §6.4). Only an exact `_id` is looked up, so
    /// `found` can't be used to search `_id`s; and an editor holding the user's unsaved work is never replaced.
    public func showDocument(
        _ connectionID: String, namespace: MongoNamespace, id documentID: BSONValue, activate wanted: Bool
    ) async throws(AppControlError) -> ShowDocumentOutcome {
        guard Self.isExactIdentifier(documentID) else {
            throw .failed(
                "`id` must be a document's exact _id: regular expressions, arrays and query operators aren't allowed.")
        }
        let id = try await connected(connectionID)
        // It puts its query in the query bar and the document in the editor: neither may hold the user's work.
        let tab = try openTab(id, namespace, section: .documents, replacing: [.query, .editor])
        guard let documents = workspace.documents(for: tab) else { throw Self.noTab }
        // `$eq` matches the value exactly: a bare regex or document would be read as a pattern or as operators.
        let filter: BSONDocument = ["_id": ["$eq": documentID]]
        let text = ShellSyntax.render(filter, style: .compact)
        documents.draft = QueryDraft(filter: text)
        workspace.rememberAgentQuery(inTab: tab.id)
        await documents.run()
        if case .failed(let problem) = documents.page {
            throw .failed(forAgent(problem.title, otherwise: Self.tabFailed))
        }
        // The page must be this query's: the user may have run another one meanwhile, or cancelled this one.
        guard documents.fieldErrors.isEmpty, !documents.wasCancelled, documents.draft.filter == text,
            case .loaded(let page) = documents.page, !page.documents.isEmpty
        else {
            return ShowDocumentOutcome(tab: await handle(tab, activate: wanted), found: false)
        }
        // The user may have started editing while the query ran.
        if Self.isUserWorking(in: documents) { throw Self.userIsWorking }
        documents.edit(row: 0, locked: true)
        return ShowDocumentOutcome(tab: await handle(tab, activate: wanted), found: true)
    }

    /// Unsaved changes in the collection's document editor, or a write waiting for the user to confirm it.
    private static func isUserWorking(in documents: DocumentsModel) -> Bool {
        documents.editor?.hasUnsavedChanges == true || documents.gate.pending != nil
    }

    private static let userIsWorking = AppControlError.unavailable(
        "The user has unsaved changes in the document editor for this collection, or a write waiting for their "
            + "confirmation, so Tallhorn won't replace it. Try again after they finish.")

    /// An `_id` an exact match can look up: never a regex, an array or `undefined` (MongoDB doesn't store those as an
    /// `_id`), and no `$`-prefixed field at any depth.
    static func isExactIdentifier(_ value: BSONValue) -> Bool {
        switch value {
        case .regex, .array, .undefined: false
        case .document(let document): !containsOperator(document)
        default: true
        }
    }

    private static func containsOperator(_ document: BSONDocument) -> Bool {
        document.contains { element in
            if element.key.hasPrefix("$") { return true }
            switch element.value {
            case .document(let nested), .array(let nested): return containsOperator(nested)
            default: return false
            }
        }
    }

    public func showExplain(
        _ connectionID: String, namespace: MongoNamespace, query: AppQuery, activate wanted: Bool
    ) async throws(AppControlError) -> ShowExplainOutcome {
        let id = try await connected(connectionID)
        switch query {
        case .find(let find):
            let tab = try openTab(id, namespace, section: .documents, replacing: .query)
            guard let documents = workspace.documents(for: tab) else { throw Self.noTab }
            documents.draft = Self.draft(for: find)
            workspace.rememberAgentQuery(inTab: tab.id)
            await documents.run()
            let explain = documents.makeExplain()
            documents.presentedExplain = explain
            let summary = await planSummary(explain, .find(Self.findQuery(documents.applied)))
            return ShowExplainOutcome(tab: await handle(tab, activate: wanted), summary: summary)
        case .pipeline(let pipeline):
            let tab = try openTab(id, namespace, section: .aggregation, replacing: .pipeline)
            guard let aggregation = workspace.aggregation(for: tab) else { throw Self.noTab }
            _ = aggregation.open(pipelineText: Self.pipelineText(pipeline))
            workspace.rememberAgentPipeline(inTab: tab.id)
            let explain = aggregation.makeExplain()
            let summary = await planSummary(explain, .aggregate(pipeline))
            return ShowExplainOutcome(tab: await handle(tab, activate: wanted), summary: summary)
        }
    }

    public func openPipelineInBuilder(
        _ connectionID: String, namespace: MongoNamespace, pipeline: [BSONDocument], activate wanted: Bool
    ) async throws(AppControlError) -> TabHandle {
        let id = try await connected(connectionID)
        let tab = try openTab(id, namespace, section: .aggregation, replacing: .pipeline)
        guard let aggregation = workspace.aggregation(for: tab) else { throw Self.noTab }
        _ = aggregation.open(pipelineText: Self.pipelineText(pipeline))
        workspace.rememberAgentPipeline(inTab: tab.id)
        await aggregation.refreshPreviews()
        return await handle(tab, activate: wanted)
    }

    public func openTabs() async -> [AppTab] {
        workspace.tabs.map { tab in
            AppTab(
                id: tab.id.uuidString, windowID: Self.windowID, connectionID: tab.connectionID.uuidString,
                namespace: tab.namespace, kind: tab.section.rawValue, title: tab.title,
                isActive: tab.id == workspace.activeTabID, hasUnsavedChanges: workspace.hasUnsavedWork(inTab: tab.id))
        }
    }

    public func focusTab(_ tabID: String) async throws(AppControlError) {
        guard let id = UUID(uuidString: tabID), workspace.tabs.contains(where: { $0.id == id }) else {
            throw .notFound(
                "No tab with id \(tabID).")
        }
        workspace.activate(id)
    }

    /// Closes a tab. Unsaved work in it (SPEC §6.4) goes only with the user's approval, which the policy asks for;
    /// without it, a tab with unsaved work is refused, including work the user started after the policy looked.
    public func closeTab(_ tabID: String, discardingUnsavedChanges: Bool) async throws(AppControlError) {
        guard let id = UUID(uuidString: tabID), workspace.tabs.contains(where: { $0.id == id }) else {
            throw .notFound(
                "No tab with id \(tabID).")
        }
        guard discardingUnsavedChanges || !workspace.hasUnsavedWork(inTab: id) else {
            throw .unavailable(
                "The tab has changes the user hasn't saved, or a write waiting for their confirmation, so Tallhorn "
                    + "won't close it. Try again after they finish.")
        }
        workspace.closeTab(id)
    }

    public func currentSelection() async -> AppSelection? {
        guard let selection = workspace.selection else { return nil }
        guard let connectionID = selection.connectionID?.uuidString else { return nil }
        guard let tab = workspace.activeTab, tab.section == .documents, let documents = workspace.documents(for: tab)
        else {
            return AppSelection(connectionID: connectionID)
        }
        let selected = documents.selection.compactMap { documents.document(at: $0) }
        return AppSelection(
            connectionID: connectionID, namespace: tab.namespace,
            queryText: documents.draft.filter.isEmpty ? nil : documents.draft.filter,
            selectedIDs: selected.compactMap { $0["_id"] }, documents: selected)
    }

    public func openQueryBuilder(
        _ connectionID: String, database: String, collection: String?, text: String, savedQueryID: UUID?, run: Bool,
        activate wanted: Bool
    ) async throws(AppControlError) -> QueryBuilderOutcome {
        guard let builder = queryBuilder else {
            throw .unavailable(
                "The Query Builder isn't available.")
        }
        let id = try connection(connectionID)
        // What runs is fixed now, before any await: the user may edit the editor while Bison is activated, and
        // agents run single read-only statements only, never scripts.
        let target = QueryBuilderModel.Target(connectionID: id, database: database, collection: collection)
        let statement: QueryStatement?
        if run {
            do throws(QueryStatementError) {
                statement = try QueryStatementParser.parse(text)
            } catch {
                throw .failed(
                    "Agents can run single queries only; scripts need you to run them.")
            }
            // Refused here, in English: the Query Builder's own refusals are written for the user, in their language.
            guard statement?.writesData != true else {
                throw .failed("Agents can't run pipelines that write ($out or $merge).")
            }
            guard statement?.collection != nil || collection != nil else {
                throw .failed("Name the collection: pass `collection`, or write db.<collection>.find(…).")
            }
        } else {
            statement = nil
        }
        // One agent request at a time, so two can't interleave their text and results in the one editor.
        guard !isQueryBuilderBusy else {
            throw .unavailable(
                "The Query Builder is busy with another agent request. Try again when it finishes.")
        }
        try refuseIfUserIsWorking(in: builder)
        isQueryBuilderBusy = true
        defer { isQueryBuilderBusy = false }
        await builder.reloadSavedQueries()
        // The user may have typed or started a run while the saved queries loaded.
        try refuseIfUserIsWorking(in: builder)
        if let savedQueryID, let saved = builder.savedQueries.first(where: { $0.id == savedQueryID }) {
            builder.open(saved)
        } else {
            builder.newQuery()
        }
        // The Query Builder lists the target's databases by connecting: as the agent, which never asks the user about
        // an SSH server's key (CONN-16).
        ConnectInitiator.$current.withValue(.agent) { builder.target = target }
        builder.text = text
        agentText = builder.text
        workspace.selection = .queryBuilder
        let activated = wanted ? await activate() : false
        guard let statement else { return QueryBuilderOutcome(executed: false, activated: activated) }
        // Starting a run replaces the one in progress: never take the editor from a run the user started meanwhile.
        guard !builder.isRunning, builder.scriptGate == nil else { throw Self.userIsRunning }
        do throws(QueryBuilderModel.AgentRunFailure) {
            let (result, duration) = try await builder.runForAgent(statement, on: target)
            let count: Int64 =
                switch result {
                case .count(let value): value
                default: Int64(result.itemCount)
                }
            return QueryBuilderOutcome(executed: true, count: count, duration: duration, activated: activated)
        } catch {
            // The Query Builder's messages are the user's, in their language; the user sees them in Bison.
            switch error {
            case .refused(let message):
                throw .failed(
                    forAgent(
                        message,
                        otherwise: "The Query Builder couldn't run this query; the user can see why in Tallhorn.")
                )
            case .failed(let problem):
                throw .failed(
                    forAgent(
                        problem.title,
                        otherwise: "The query failed in Tallhorn; the user can see why in the Query Builder."))
            case .connectionFailed(let agentText):
                throw .failed(agentText)
            case .cancelled: return QueryBuilderOutcome(executed: false, activated: activated)
            }
        }
    }

    /// Bison's text for the user (a problem's title, a refusal), for an agent: as it is when Bison runs in English,
    /// otherwise `english`, since agent-facing text stays English.
    private func forAgent(_ localized: String, otherwise english: String) -> String {
        AgentFacingText.choose(localized, otherwise: english, englishUI: englishUI)
    }

    private static let tabFailed = "The query failed in Tallhorn. The user can see why in the tab."
    private static let noTab = AppControlError.failed("Tallhorn couldn't open a tab for this collection.")
    private static let dashboardFailed =
        "The dashboard change failed in Tallhorn. The user can see why in the dashboard."

    /// Refuses while the Query Builder holds the user's work: a run in progress (a script waiting for them to confirm
    /// a write among them), or text they haven't saved. Replacing either would lose it, and starting a run would
    /// cancel theirs (H7).
    private func refuseIfUserIsWorking(in builder: QueryBuilderModel) throws(AppControlError) {
        if builder.isRunning || builder.scriptGate != nil { throw Self.userIsRunning }
        if builder.hasUnsavedChanges, builder.text != agentText {
            throw .unavailable(
                "The Query Builder has text the user hasn't saved, so Tallhorn won't replace it. Ask the user to save or "
                    + "clear it, then try again.")
        }
    }

    private static let userIsRunning = AppControlError.unavailable(
        "The user is running something in the Query Builder, so Tallhorn won't replace or stop it. Try again when it "
            + "finishes.")

    // MARK: Dashboards (DSH-07)

    /// The dashboards as the policy checks them. Reading them reloads and runs nothing (`dashboardsForAgent`), so
    /// nothing runs that the policy hasn't checked.
    public func dashboards() async -> [AppDashboard] {
        guard let dashboards else { return [] }
        return await dashboards.dashboardsForAgent().map { agentView(of: $0.dashboard, id: $0.id) }
    }

    /// A dashboard as agents see it: each widget with the connection its name means on this Mac now (DSH-02). The
    /// policy checks this, and an agent's open compares what it would run with it.
    private func agentView(of dashboard: Dashboard, id: String) -> AppDashboard {
        let widgets = dashboard.widgets.map { widget in
            AppDashboard.Widget(widget, connectionID: widget.source.flatMap { meaning(of: $0.connection) }?.uuidString)
        }
        return AppDashboard(id: id, title: dashboard.title, refresh: dashboard.refresh, widgets: widgets)
    }

    /// The connection a widget's connection name means on this Mac now (DSH-02): the one the user chose for it, else
    /// the only connection with that name.
    private func meaning(of name: String) -> UUID? {
        let bindings = dashboards?.library.bindings ?? DashboardBindings()
        return bindings.resolve(name, among: workspace.connections.map { ($0.id, $0.profile.name) })
    }

    /// Shows the dashboard the policy checked, and runs it only while it's that version (DSH-07).
    public func openDashboard(_ dashboard: AppDashboard, activate wanted: Bool) async throws(AppControlError) -> Bool {
        _ = try await open(dashboard)
        return wanted ? await activate() : false
    }

    public func saveDashboard(
        _ dashboard: AppDashboard?, title: String?, refresh: Dashboard.Refresh?, activate wanted: Bool
    ) async throws(AppControlError) -> DashboardOutcome {
        let model: DashboardModel
        if let dashboard {
            model = try await open(dashboard)
        } else {
            model = try await create(title ?? String(localized: "common.newDashboard", defaultValue: "New Dashboard"))
        }
        let before = model.saveCheckpoint
        model.editForAgent {
            if dashboard != nil, let title { model.setTitle(title) }
            if let refresh { model.setRefresh(refresh) }
        }
        try await saved(model, since: before)
        return DashboardOutcome(
            dashboardID: model.id, created: dashboard == nil, activated: wanted ? await activate() : false)
    }

    public func saveDashboardWidget(
        _ widget: DashboardWidget, connectionID: String?, to dashboard: AppDashboard?, newTitle: String?,
        position: Int?, activate wanted: Bool
    ) async throws(AppControlError) -> DashboardWidgetOutcome {
        let connection = try connectionID.map { id throws(AppControlError) in try self.connection(id) }
        // A name that doesn't mean the connection (DSH-02) is refused before anything is created, opened or run; it's
        // checked again just before the save, which nothing suspends.
        if let connection, let name = widget.source?.connection {
            try await available().library.ready()
            guard meaning(of: name) == connection else { throw Self.nameMeansAnotherConnection(name) }
        }
        let model: DashboardModel
        if let dashboard {
            model = try await open(dashboard)
        } else {
            model = try await create(
                newTitle ?? String(localized: "common.newDashboard", defaultValue: "New Dashboard"))
        }
        let before = model.saveCheckpoint
        // Where the call was checked: the connection it passed, else where the checked widget runs (DSH-02, DSH-07).
        let checkedWidget = dashboard?.widgets.first { $0.widget.id == widget.id }
        // One whose name means no connection here runs nowhere: what it reads isn't agents' to change, unless the call
        // puts it on a connection (the policy refuses this first).
        if connection == nil, let checkedWidget, checkedWidget.connectionID == nil,
            let old = checkedWidget.widget.source, let new = widget.source, !Self.readsTheSame(new, old)
        {
            throw .unavailable(DashboardRefusal.runsNowhere)
        }
        guard
            model.saveForAgent(
                widget, runningOn: connection ?? checkedWidget?.connectionID.flatMap(UUID.init(uuidString:)))
        else {
            guard connection != nil else { throw Self.dashboardChanged }
            throw Self.nameMeansAnotherConnection(widget.source?.connection ?? "")
        }
        if let position { model.editForAgent { model.move(widget.id, to: position) } }
        try await saved(model, since: before)
        return DashboardWidgetOutcome(
            dashboardID: model.id, widgetID: widget.id, created: dashboard == nil,
            activated: wanted ? await activate() : false)
    }

    public func removeDashboardWidget(_ widgetID: String, from dashboard: AppDashboard, activate wanted: Bool)
        async throws(AppControlError) -> Bool
    {
        let model = try await open(dashboard)
        guard model.dashboard.widgets.contains(where: { $0.id == widgetID }) else {
            throw .notFound(
                "No widget “\(widgetID)” in “\(model.dashboard.title)”.")
        }
        let before = model.saveCheckpoint
        model.editForAgent { model.remove(widgetID) }
        try await saved(model, since: before)
        return wanted ? await activate() : false
    }

    public func deleteDashboard(_ id: String) async throws(AppControlError) {
        let dashboards = try available()
        // Only the list: reloading the open dashboard would run its file's latest version, which no policy checked.
        await dashboards.refreshList()
        guard dashboards.summaries.contains(where: { $0.id == id }) else { throw Self.noDashboard(id) }
        await dashboards.delete(id)
        if let problem = dashboards.problem {
            dashboards.dismissProblem()
            throw .failed(forAgent(problem.message, otherwise: Self.dashboardFailed))
        }
    }

    private func available() throws(AppControlError) -> DashboardsModel {
        guard let dashboards else {
            throw .unavailable(
                "Dashboards aren't available.")
        }
        return dashboards
    }

    private static func noDashboard(_ id: String) -> AppControlError {
        .notFound(
            "No dashboard “\(id)”. Call list_dashboards.")
    }

    /// Selects and opens the dashboard the policy checked (the user sees what the agent changes), only while what
    /// Bison would show and run is that version: the same widgets on the same connections (DSH-07).
    private func open(_ checked: AppDashboard) async throws(AppControlError) -> DashboardModel {
        let dashboards = try available()
        await dashboards.refreshList()
        guard dashboards.summaries.contains(where: { $0.id == checked.id }) else { throw Self.noDashboard(checked.id) }
        do throws(DashboardsModel.AgentOpenRefusal) {
            return try await dashboards.openForAgent(checked.id) { dashboard in
                Self.isSameVersion(agentView(of: dashboard, id: checked.id).widgets, as: checked.widgets)
            }
        } catch {
            switch error {
            case .changed: throw Self.dashboardChanged
            case .userMovedOn:
                throw .unavailable(
                    "Something else was opened in Tallhorn meanwhile (by the user or another call), so Tallhorn didn't show "
                        + "the dashboard. Try again later.")
            case .unreadable(let problem): throw .failed(forAgent(problem.message, otherwise: Self.dashboardFailed))
            }
        }
    }

    /// Whether `widgets`, and the connections they run on, are `checked` to the byte: Swift's `==` takes canonically
    /// equivalent text as equal, MongoDB doesn't ("café" composed and decomposed are two databases).
    private static func isSameVersion(_ widgets: [AppDashboard.Widget], as checked: [AppDashboard.Widget]) -> Bool {
        func bytes(_ widgets: [AppDashboard.Widget]) -> Data {
            DashboardFile.encode(Dashboard(title: "", widgets: widgets.map(\.widget)))
        }
        return widgets.map(\.connectionID) == checked.map(\.connectionID) && bytes(widgets) == bytes(checked)
    }

    /// Whether two sources read the same, to the byte (as `isSameVersion`).
    private static func readsTheSame(_ source: DataSource, _ other: DataSource) -> Bool {
        func bytes(_ source: DataSource) -> Data {
            let widget = DashboardWidget(id: "", title: "", kind: .table(TableSpec()), source: source)
            return DashboardFile.encode(Dashboard(title: "", widgets: [widget]))
        }
        return bytes(source) == bytes(other)
    }

    private static let dashboardChanged = AppControlError.unavailable(
        "The dashboard changed since this call was checked (its file, or the connections its widgets run on), so "
            + "Tallhorn didn't show or change it. Call list_dashboards and try again.")

    private static func nameMeansAnotherConnection(_ name: String) -> AppControlError {
        .unavailable(DashboardRefusal.nameMeansAnotherConnection(name))
    }

    private func create(_ title: String) async throws(AppControlError) -> DashboardModel {
        let dashboards = try available()
        guard let id = await dashboards.create(title: title), let model = dashboards.current, model.id == id else {
            let message =
                dashboards.problem.map { forAgent($0.message, otherwise: Self.dashboardFailed) }
                ?? "Couldn't create the dashboard."
            dashboards.dismissProblem()
            throw .failed(message)
        }
        return model
    }

    /// Waits for the file to be written, and reports what the agent's change made fail (not what already had).
    private func saved(_ model: DashboardModel, since before: DashboardModel.SaveCheckpoint)
        async throws(AppControlError)
    {
        await model.flush()
        if model.saveConflicts > before.conflicts {
            // Bison shows the file's version; the agent needs to read the dashboard again before changing it.
            model.dismissProblem()
            throw .failed(
                "The dashboard's file changed outside Tallhorn (a git pull, for example), so this change wasn't saved. "
                    + "Tallhorn now shows the file's version: call list_dashboards and try again.")
        }
        if let problem = model.problem, problem != before.problem {
            model.dismissProblem()
            throw .failed(forAgent(problem.message, otherwise: Self.dashboardFailed))
        }
    }

    // MARK: Helpers

    /// The query bar text for a find (compact shell syntax).
    static func draft(for query: FindQuery) -> QueryDraft {
        QueryDraft(
            filter: query.filter.isEmpty ? "" : ShellSyntax.render(query.filter, style: .compact),
            projection: query.projection.map { ShellSyntax.render($0, style: .compact) } ?? "",
            sort: query.sort.map { ShellSyntax.render($0, style: .compact) } ?? "",
            collation: query.collation.map { ShellSyntax.render($0, style: .compact) } ?? "",
            limit: query.limit > 0 ? String(query.limit) : "", skip: query.skip > 0 ? String(query.skip) : "")
    }

    static func findQuery(_ query: CompiledQuery) -> FindQuery {
        FindQuery(
            filter: query.filter, projection: query.projection, sort: query.sort, collation: query.collation,
            skip: query.skip, limit: query.limit ?? 0)
    }

    static func pipelineText(_ pipeline: [BSONDocument]) -> String {
        "[\n" + pipeline.map { ShellSyntax.render($0, style: .compact) }.joined(separator: ",\n") + "\n]"
    }

    private func planSummary(_ explain: ExplainModel?, _ target: ExplainTarget) async -> String? {
        guard let explain else { return nil }
        await explain.explain(target)
        return explain.summary.value?.planDescription
    }
}

/// The `AppController` agents talk to: hops onto the main actor, where `WorkspaceAppDriver` works on the workspace.
///
/// Only agents use it (the MCP layer's tools, and its policy's lookups before them), so every call runs as the agent's,
/// whoever makes it: whatever it sets off in the app, even indirectly (a dashboard's widgets, a view's reaction to the
/// selection), connects as the agent and never asks the user about an SSH server's key (CONN-16).
public struct WorkspaceAppController: AppController {
    let driver: WorkspaceAppDriver

    public init(driver: WorkspaceAppDriver) { self.driver = driver }

    private func asAgent<T>(_ call: () async throws(AppControlError) -> T) async throws(AppControlError) -> T {
        try await ConnectInitiator.run(as: .agent, call)
    }

    public func openConnection(_ connectionID: String, activate: Bool) async throws(AppControlError)
        -> OpenConnectionOutcome
    {
        try await asAgent { () async throws(AppControlError) in
            try await driver.openConnection(connectionID, activate: activate)
        }
    }

    public func openCollection(
        _ connectionID: String, namespace: MongoNamespace, view: CollectionView, activate: Bool
    ) async throws(AppControlError) -> TabHandle {
        try await asAgent { () async throws(AppControlError) in
            try await driver.openCollection(connectionID, namespace: namespace, view: view, activate: activate)
        }
    }

    public func showQuery(
        _ connectionID: String, namespace: MongoNamespace, query: AppQuery, execute: Bool, activate: Bool
    ) async throws(AppControlError) -> ShowQueryOutcome {
        try await asAgent { () async throws(AppControlError) in
            try await driver.showQuery(
                connectionID, namespace: namespace, query: query, execute: execute, activate: activate)
        }
    }

    public func showDocument(
        _ connectionID: String, namespace: MongoNamespace, id: BSONValue, activate: Bool
    ) async throws(AppControlError) -> ShowDocumentOutcome {
        try await asAgent { () async throws(AppControlError) in
            try await driver.showDocument(connectionID, namespace: namespace, id: id, activate: activate)
        }
    }

    public func showExplain(
        _ connectionID: String, namespace: MongoNamespace, query: AppQuery, activate: Bool
    ) async throws(AppControlError) -> ShowExplainOutcome {
        try await asAgent { () async throws(AppControlError) in
            try await driver.showExplain(connectionID, namespace: namespace, query: query, activate: activate)
        }
    }

    public func openPipelineInBuilder(
        _ connectionID: String, namespace: MongoNamespace, pipeline: [BSONDocument], activate: Bool
    ) async throws(AppControlError) -> TabHandle {
        try await asAgent { () async throws(AppControlError) in
            try await driver.openPipelineInBuilder(
                connectionID, namespace: namespace, pipeline: pipeline, activate: activate)
        }
    }

    public func openTabs() async -> [AppTab] { await ConnectInitiator.run(as: .agent) { await driver.openTabs() } }

    public func focusTab(_ tabID: String) async throws(AppControlError) {
        try await asAgent { () async throws(AppControlError) in try await driver.focusTab(tabID) }
    }

    public func closeTab(_ tabID: String, discardingUnsavedChanges: Bool) async throws(AppControlError) {
        try await asAgent { () async throws(AppControlError) in
            try await driver.closeTab(tabID, discardingUnsavedChanges: discardingUnsavedChanges)
        }
    }

    public func currentSelection() async -> AppSelection? {
        await ConnectInitiator.run(as: .agent) { await driver.currentSelection() }
    }

    public func openQueryBuilder(
        _ connectionID: String, database: String, collection: String?, text: String, savedQueryID: UUID?, run: Bool,
        activate: Bool
    ) async throws(AppControlError) -> QueryBuilderOutcome {
        try await asAgent { () async throws(AppControlError) in
            try await driver.openQueryBuilder(
                connectionID, database: database, collection: collection, text: text, savedQueryID: savedQueryID,
                run: run, activate: activate)
        }
    }

    public func dashboards() async -> [AppDashboard] {
        await ConnectInitiator.run(as: .agent) { await driver.dashboards() }
    }

    public func openDashboard(_ dashboard: AppDashboard, activate: Bool) async throws(AppControlError) -> Bool {
        try await asAgent { () async throws(AppControlError) in
            try await driver.openDashboard(dashboard, activate: activate)
        }
    }

    public func saveDashboard(_ dashboard: AppDashboard?, title: String?, refresh: Dashboard.Refresh?, activate: Bool)
        async throws(AppControlError) -> DashboardOutcome
    {
        try await asAgent { () async throws(AppControlError) in
            try await driver.saveDashboard(dashboard, title: title, refresh: refresh, activate: activate)
        }
    }

    public func saveDashboardWidget(
        _ widget: DashboardWidget, connectionID: String?, to dashboard: AppDashboard?, newTitle: String?,
        position: Int?, activate: Bool
    ) async throws(AppControlError) -> DashboardWidgetOutcome {
        try await asAgent { () async throws(AppControlError) in
            try await driver.saveDashboardWidget(
                widget, connectionID: connectionID, to: dashboard, newTitle: newTitle, position: position,
                activate: activate)
        }
    }

    public func removeDashboardWidget(_ widgetID: String, from dashboard: AppDashboard, activate: Bool)
        async throws(AppControlError) -> Bool
    {
        try await asAgent { () async throws(AppControlError) in
            try await driver.removeDashboardWidget(widgetID, from: dashboard, activate: activate)
        }
    }

    public func deleteDashboard(_ id: String) async throws(AppControlError) {
        try await asAgent { () async throws(AppControlError) in try await driver.deleteDashboard(id) }
    }
}
