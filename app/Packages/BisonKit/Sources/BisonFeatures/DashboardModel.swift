import BSONCore
import BisonDomain
import Foundation
import Observation
import SuiteCore

/// One open dashboard (DSH-03…DSH-06): runs its widgets, refreshes them, and edits the file.
@Observable
public final class DashboardModel {
    /// What a widget shows right now.
    public enum WidgetState: Equatable, Sendable {
        case idle
        case loading
        case loaded(WidgetContent)
        case failed(Problem)
        /// Can't run as written (an invalid query, `$where`, a write): only editing the widget helps, so it isn't
        /// offered again (QA F-M12-4).
        case refused(Problem)
        /// Stopped before it finished (QA F-M12-4: it read "Not run yet").
        case cancelled
        /// No local connection matches the widget's alias; the user picks one (DSH-02).
        case needsConnection(alias: String)
    }

    public enum WidgetContent: Equatable, Sendable {
        case chart(ChartData)
        case rows([BSONDocument], truncated: Bool)
        case metric(MetricValue?)
    }

    /// What an agent's change is checked against: the conflicts and problem before it.
    struct SaveCheckpoint: Equatable {
        let conflicts: Int
        let problem: Problem?
    }

    /// Widgets run at most this many at a time, so a big dashboard doesn't take over the pool.
    public static let concurrency = 4

    public let id: String
    public private(set) var dashboard: Dashboard
    public private(set) var states: [String: WidgetState] = [:]
    public var isEditing = false
    /// The widget being added or edited (the builder sheet shows it). A builder that's replaced or closed stops
    /// sampling and previewing.
    public var builder: WidgetBuilderModel? {
        didSet { if oldValue !== builder { oldValue?.stop() } }
    }
    public private(set) var problem: Problem?
    /// Saves refused because the file had changed outside Bison (the dashboard then shows the file's version).
    private(set) var saveConflicts = 0
    /// How saving stands now, to tell later what a change caused (an agent's report).
    var saveCheckpoint: SaveCheckpoint { SaveCheckpoint(conflicts: saveConflicts, problem: problem) }
    public private(set) var lastRefreshed: Date?
    public var isRunning: Bool { running != nil }
    /// Registers edits for Undo (DSH-06): the window's, given when the dashboard opens, so edits made while it isn't
    /// on screen (an agent's) can be undone too.
    public var undoManager: UndoManager? {
        didSet { if oldValue !== undoManager { oldValue?.removeAllActions(withTarget: self) } }
    }

    private let workspace: WorkspaceModel
    private let library: DashboardLibrary
    /// The store the dashboard was opened from: edits and Undo write there even if the library moves to another
    /// folder meanwhile.
    private let store: any DashboardStore
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Date
    private var running: Task<Void, Never>?
    private var runGeneration = 0
    /// Widgets of the run in progress that haven't finished: a run that replaces it runs them too.
    private var unfinished: Set<String> = []
    private var saving: Task<Void, Never>?
    private var pendingSaves = 0
    /// The file's revision when last read or saved; nil until known (every save then writes).
    private var revision: DashboardRevision?
    /// Counts the times the dashboard was replaced by its file's version; edits from before can't be saved.
    private var epoch = 0
    /// Set while an agent's call edits the dashboard (`editForAgent`).
    private var editingForAgent = false
    /// The version shown after an agent's save met a changed file runs only once someone runs it (the user's Refresh,
    /// or a call whose policy checked it), not on the refresh interval: no policy checked it (DSH-07).
    private var waitsForRefresh = false

    public init(
        id: String, dashboard: Dashboard, revision: DashboardRevision? = nil, workspace: WorkspaceModel,
        library: DashboardLibrary, undoManager: UndoManager? = nil, clock: any Clock<Duration> = ContinuousClock(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.id = id
        self.dashboard = dashboard
        self.revision = revision
        self.workspace = workspace
        self.library = library
        store = library.store
        self.undoManager = undoManager
        self.clock = clock
        self.now = now
    }

    public func state(of widget: DashboardWidget) -> WidgetState { states[widget.id] ?? .idle }

    // MARK: Running (DSH-04, DSH-05)

    /// Runs every widget that has a query (or only `widgetIDs`), replacing a run in progress. The replaced run's
    /// widgets that are still loading run again in this one, so none is left loading.
    public func run(_ widgetIDs: Set<String>? = nil) {
        waitsForRefresh = false
        let wanted = widgetIDs.map { $0.union(unfinished) }
        running?.cancel()
        runGeneration += 1
        let generation = runGeneration
        // Prepared now: widgets that can't run say why right away, and the others show they're loading.
        var queue: [Prepared] = []
        for widget in dashboard.widgets where widget.runsQuery && (wanted?.contains(widget.id) ?? true) {
            guard let prepared = prepare(widget) else { continue }
            states[widget.id] = .loading
            queue.append(prepared)
        }
        unfinished = Set(queue.map(\.widget.id))
        running = Task {
            await self.execute(queue, generation: generation)
            if generation == self.runGeneration {
                self.running = nil
                self.lastRefreshed = self.now()
            }
        }
    }

    /// Runs and waits (tests, refresh loops, agents).
    public func runAndWait(_ widgetIDs: Set<String>? = nil) async {
        run(widgetIDs)
        await settled()
    }

    /// Waits until no run is in progress (one that replaces the current run is waited for too).
    public func settled() async {
        while let task = running { await task.value }
    }

    public func cancel() {
        running?.cancel()
        running = nil
        runGeneration += 1
        unfinished = []
        for (id, state) in states where state == .loading { states[id] = .cancelled }
    }

    /// Re-runs on the dashboard's interval until cancelled (the view ties it to being visible). Bison's own refresh,
    /// not the user's: its connects never ask about a new SSH host key, nor again after the user declined one
    /// (CONN-16).
    public func autoRefresh() async {
        while let interval = dashboard.refresh.interval, !Task.isCancelled {
            do {
                try await clock.sleep(for: interval)
            } catch {
                return
            }
            if waitsForRefresh { continue }
            await ConnectInitiator.$current.withValue(.background) { await runAndWait() }
        }
    }

    /// The local connection for `alias` from now on (DSH-02), then runs the widgets that use it.
    public func bind(_ alias: String, to connection: UUID) async {
        do {
            try await library.bind(alias, to: connection)
        } catch {
            problem = Problem(
                title: String(
                    localized: "dashboard.couldntRememberTheConnection",
                    defaultValue: "Couldn't remember the connection"), message: error.localizedDescription)
        }
        run(Set(dashboard.widgets.filter { $0.source?.connection == alias }.map(\.id)))
    }

    /// The local connection a widget runs on, if its alias resolves.
    public func resolvedConnection(_ widget: DashboardWidget) -> UUID? {
        guard let alias = widget.source?.connection else { return nil }
        return library.bindings.resolve(alias, among: workspace.connections.map { ($0.id, $0.profile.name) })
    }

    // MARK: Agents (DSH-02, DSH-07)

    /// Saves (and runs) an agent's widget only where the agent's call was checked: its name must mean `connection` on
    /// this Mac right now (nil: no connection, so it doesn't run). Agents never change what a name means: that's the
    /// user's choice (DSH-02), and it moves every widget with that name, in every dashboard. Nothing suspends between
    /// the check and the run, so a choice the user makes meanwhile can't send the widget elsewhere.
    func saveForAgent(_ widget: DashboardWidget, runningOn connection: UUID?) -> Bool {
        guard widget.source == nil || resolvedConnection(widget) == connection else { return false }
        editForAgent { save(widget) }
        return true
    }

    /// Makes the edits in `change` an agent's call's (DSH-07). If saving one finds the file changed outside Bison since
    /// the call checked it, the dashboard shows the file's version as it always does (DSH-01), but doesn't run it: no
    /// policy checked that version. The user runs it with Refresh.
    func editForAgent(_ change: () -> Void) {
        let outer = editingForAgent
        editingForAgent = true
        defer { editingForAgent = outer }
        change()
    }

    /// The dashboard as an agent's call sees it: its file's version when that changed outside Bison since it was read
    /// (and no edit is still being saved), else what it shows. Reads only: unlike Reload, nothing changes or runs, so
    /// nothing runs before the policy has checked it.
    func versionForAgent() async throws -> Dashboard {
        try await newerFile()?.dashboard ?? dashboard
    }

    /// Reload for an agent's call: brings the dashboard up to its file, but only when what it then shows, and runs,
    /// is what `isChecked` approves (the version the call was checked against); otherwise nothing changes and it
    /// returns false. Nothing suspends between the check and the run.
    func reloadForAgent(_ isChecked: (Dashboard) -> Bool) async throws -> Bool {
        let newer = try await newerFile()
        guard isChecked(newer?.dashboard ?? dashboard) else { return false }
        if let newer { replace(with: newer.dashboard, revision: newer.revision) }
        return true
    }

    /// The file's version when it's newer than what the dashboard shows: changed outside Bison since it was read or
    /// saved. An edit saved or being saved meanwhile is newer than what was read (`reloadFromDisk` decides the same
    /// way). Waits for pending saves first, so the file has this dashboard's own edits.
    private func newerFile() async throws -> (dashboard: Dashboard, revision: DashboardRevision)? {
        await flush()
        let (epoch, expected) = (epoch, revision)
        let file = try await store.read(id)
        let newer = epoch == self.epoch && expected == revision && pendingSaves == 0 && file.revision != expected
        return newer ? file : nil
    }

    private func execute(_ queue: [Prepared], generation: Int) async {
        await withTaskGroup(of: (String, WidgetState).self) { group in
            var next = 0
            while next < min(Self.concurrency, queue.count) {
                let prepared = queue[next]
                group.addTask { (prepared.widget.id, await Self.load(prepared)) }
                next += 1
            }
            while let (id, state) = await group.next() {
                // A replaced run's results are stale: the run that replaced it loads these widgets again.
                if !Task.isCancelled, generation == runGeneration {
                    states[id] = state
                    unfinished.remove(id)
                }
                if next < queue.count {
                    let prepared = queue[next]
                    group.addTask { (prepared.widget.id, await Self.load(prepared)) }
                    next += 1
                }
            }
        }
    }

    /// Everything a widget needs to run off the main actor, or nil when it can't run (its state then says why).
    private func prepare(_ widget: DashboardWidget) -> Prepared? {
        guard let source = widget.source else { return nil }
        guard let connection = resolvedConnection(widget), let node = workspace.node(connection) else {
            states[widget.id] = .needsConnection(alias: source.connection)
            return nil
        }
        let statement: QueryStatement
        let collection: String
        switch Self.statement(for: source, now: now()) {
        case .success(let (built, name)):
            statement = built
            collection = name
        case .failure(let problem):
            states[widget.id] = .refused(problem)
            return nil
        }
        let defaults = workspace.queryDefaults()
        let limit: Int
        if case .metric = widget.kind { limit = 1 } else { limit = source.limit }
        return Prepared(
            widget: widget, statement: statement, chart: source.chart,
            namespace: MongoNamespace(database: source.database, collection: collection),
            runner: QueryRunner(pageSize: limit, maxTimeMS: defaults.maxTimeMS), connection: connection,
            workspace: workspace)
    }

    /// What a widget's source runs, and on which collection: the built pipeline (DSH-08; relative date filters
    /// count back from `now`) or the typed query, after the safety checks. Shared with the widget builder's preview.
    nonisolated public static func statement(for source: DataSource, now: Date) -> Result<
        (QueryStatement, String), Problem
    > {
        let statement: QueryStatement
        if let chart = source.chart {
            guard let collection = source.collection, !collection.isEmpty else {
                return .failure(
                    Problem(
                        title: String(localized: "dashboard.noCollection", defaultValue: "No collection"),
                        message: String(
                            localized: "dashboard.chooseTheCollectionThis",
                            defaultValue: "Choose the collection this widget reads.")))
            }
            do throws(ChartQueryError) {
                statement = .aggregate(
                    collection: collection, pipeline: try ChartPipeline.build(chart, now: now, limit: source.limit))
            } catch {
                return .failure(
                    Problem(
                        title: String(
                            localized: "dashboard.theWidgetIsntComplete", defaultValue: "The widget isn't complete"),
                        message: error.message))
            }
        } else {
            do throws(QueryStatementError) {
                statement = try QueryStatementParser.parse(source.query)
            } catch {
                return .failure(
                    Problem(
                        title: String(localized: "dashboard.theQueryIsntValid", defaultValue: "The query isn't valid"),
                        message: error.message))
            }
        }
        if let refusal = refusal(statement, source: source) { return .failure(refusal) }
        guard let collection = statement.collection ?? source.collection else {
            return .failure(
                Problem(
                    title: String(localized: "dashboard.noCollection", defaultValue: "No collection"),
                    message: String(
                        localized: "dashboard.nameTheCollectionIn",
                        defaultValue: "Name the collection in the query (db.orders.find()) or in the widget."))
            )
        }
        return .success((statement, collection))
    }

    /// Shared files are untrusted (DSH-05): no writes (the parser refuses them), no `$out`/`$merge`, and no
    /// server-side JavaScript.
    nonisolated static func refusal(_ statement: QueryStatement, source: DataSource) -> Problem? {
        if statement.writesData {
            return Problem(
                title: String(localized: "dashboard.dashboardsOnlyRead", defaultValue: "Dashboards only read"),
                message: String(
                    localized: "dashboard.thisPipelineWritesWith",
                    defaultValue: "This pipeline writes with $out or $merge, so it doesn't run here."))
        }
        let operation = statement.operation(database: source.database, collection: source.collection ?? "_")
        if let forbidden = SafetyValidator.forbiddenOperatorPaths(in: operation).first {
            return Problem(
                title: String(localized: "dashboard.notAllowedInDashboards", defaultValue: "Not allowed in dashboards"),
                message: String(
                    localized: "dashboard.runsJavascriptOnThe",
                    defaultValue: "\(forbidden.key) runs JavaScript on the server, so it doesn't run here."))
        }
        return nil
    }

    private struct Prepared: Sendable {
        let widget: DashboardWidget
        let statement: QueryStatement
        let chart: ChartQuery?
        let namespace: MongoNamespace
        let runner: QueryRunner
        let connection: UUID
        let workspace: WorkspaceModel

        @MainActor func client() async -> Result<any DatabaseClient, Problem> {
            await workspace.connect(connection)
            if let client = workspace.client(for: connection) { return .success(client) }
            if case .failed(let problem)? = workspace.node(connection)?.state { return .failure(problem) }
            return .failure(
                Problem(
                    title: String(localized: "common.notConnected", defaultValue: "Not connected"),
                    message: String(localized: "dashboard.connectAndTryAgain", defaultValue: "Connect and try again."))
            )
        }
    }

    nonisolated private static func load(_ prepared: Prepared) async -> WidgetState {
        let client: any DatabaseClient
        switch await prepared.client() {
        case .success(let value): client = value
        case .failure(let problem): return .failed(problem)
        }
        do {
            let result = try await prepared.runner.run(prepared.statement, in: prepared.namespace, client: client)
            return .loaded(await content(result, kind: prepared.widget.kind, chart: prepared.chart))
        } catch is CancellationError {
            return .cancelled
        } catch let refusal as QueryRunner.Refusal {
            return .refused(
                Problem(
                    title: String(localized: "dashboard.dashboardsOnlyRead", defaultValue: "Dashboards only read"),
                    message: refusal.message))
        } catch {
            return .failed(Problem.unexpected(error))
        }
    }

    /// A result as what the widget shows. Built widgets (DSH-08) name their own rows, so their chart, table or
    /// number reads those names instead of the widget's typed settings.
    @concurrent nonisolated public static func content(
        _ result: QueryResult, kind: DashboardWidget.Kind, chart: ChartQuery? = nil
    ) async -> WidgetContent {
        let truncated: Bool
        switch result {
        case .documents(_, let more), .values(_, let more): truncated = more
        case .count: truncated = false
        }
        var rows = DashboardData.rows(result)
        if let chart { rows = ChartPipeline.finish(rows, chart) }
        switch kind {
        case .chart(let spec):
            guard let chart else { return .chart(DashboardData.chart(rows, spec: spec)) }
            let data = DashboardData.chart(
                ChartPipeline.unpivot(rows, chart), spec: ChartPipeline.chartSpec(for: chart, mark: spec.mark))
            if case .number(let size)? = chart.dimension?.binning { return .chart(data.binned(by: size)) }
            return .chart(data)
        case .table(let spec):
            let columns = chart == nil ? spec.columns : []
            return .rows(DashboardData.table(rows, columns: columns), truncated: truncated)
        case .metric(let spec):
            guard let chart else { return .metric(DashboardData.metric(result, spec: spec)) }
            let field = ChartPipeline.names(for: chart).values.first
            return .metric(
                DashboardData.metric(.documents(rows, hasMore: false), spec: MetricSpec(field: field, unit: spec.unit)))
        case .text:
            return .rows([], truncated: false)
        }
    }

    // MARK: Editing (DSH-06)

    public func setTitle(_ title: String) {
        let trimmed = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Dashboard.maxTitleLength))
        guard !trimmed.isEmpty, trimmed != dashboard.title else { return }
        edit(String(localized: "dashboard.renameDashboard", defaultValue: "Rename Dashboard")) { $0.title = trimmed }
    }

    public func setRefresh(_ refresh: Dashboard.Refresh) {
        guard refresh != dashboard.refresh else { return }
        edit(String(localized: "dashboard.changeRefresh", defaultValue: "Change Refresh")) { $0.refresh = refresh }
    }

    /// Adds or replaces (same id) a widget, then runs it.
    public func save(_ widget: DashboardWidget) {
        let exists = dashboard.widgets.contains { $0.id == widget.id }
        if !exists, dashboard.widgets.count >= Dashboard.maxWidgets {
            problem = Problem(
                title: String(localized: "dashboard.tooManyWidgets", defaultValue: "Too many widgets"),
                message: String(
                    localized: "dashboard.aDashboardCanHave",
                    defaultValue: "A dashboard can have at most \(Dashboard.maxWidgets) widgets."))
            return
        }
        edit(
            exists
                ? String(localized: "dashboard.editWidget", defaultValue: "Edit Widget")
                : String(localized: "dashboard.addWidget", defaultValue: "Add Widget")
        ) { dashboard in
            if let index = dashboard.widgets.firstIndex(where: { $0.id == widget.id }) {
                dashboard.widgets[index] = widget
            } else {
                dashboard.widgets.append(widget)
            }
        }
        if widget.runsQuery { run([widget.id]) } else { states[widget.id] = nil }
    }

    public func remove(_ widgetID: String) {
        edit(String(localized: "dashboard.removeWidget", defaultValue: "Remove Widget")) {
            $0.widgets.removeAll { $0.id == widgetID }
        }
        states[widgetID] = nil
    }

    /// Moves a widget to `position` (0 = first), clamped to the dashboard.
    public func move(_ widgetID: String, to position: Int) {
        guard let index = dashboard.widgets.firstIndex(where: { $0.id == widgetID }) else { return }
        move(widgetID, by: min(max(position, 0), dashboard.widgets.count - 1) - index)
    }

    /// Moves a widget `offset` places (−1 earlier, +1 later), within bounds.
    public func move(_ widgetID: String, by offset: Int) {
        guard let index = dashboard.widgets.firstIndex(where: { $0.id == widgetID }) else { return }
        let target = min(max(index + offset, 0), dashboard.widgets.count - 1)
        guard target != index else { return }
        edit(String(localized: "dashboard.moveWidget", defaultValue: "Move Widget")) { dashboard in
            let widget = dashboard.widgets.remove(at: index)
            dashboard.widgets.insert(widget, at: target)
        }
    }

    public func dismissProblem() { problem = nil }

    /// Opens the builder for a new widget, prefilled from the last widget's connection and database.
    public func beginAddingWidget() {
        isEditing = true
        builder = makeBuilder(WidgetDraft(after: dashboard.widgets.last { $0.source != nil }))
    }

    public func beginEditing(_ widgetID: String) {
        guard let widget = dashboard.widgets.first(where: { $0.id == widgetID }) else { return }
        builder = makeBuilder(WidgetDraft(editing: widget))
    }

    /// Opens the builder again on a draft that was put aside (its dashboard closed while it was open).
    public func resume(_ draft: WidgetDraft) {
        isEditing = true
        builder = makeBuilder(draft)
    }

    public func cancelDraft() {
        builder = nil
    }

    /// Closes the builder and hands back its draft, for when the dashboard is closed under it.
    public func closeBuilder() -> WidgetDraft? {
        defer { builder = nil }
        return builder?.draft
    }

    /// Saves the builder's widget (binding its alias to the connection chosen in the builder); false, and the
    /// builder stays open, while it isn't complete.
    @discardableResult
    public func commitDraft() async -> Bool {
        guard let builder, let widget = builder.widget else { return false }
        self.builder = nil
        if let alias = widget.source?.connection, let connection = builder.connectionID,
            library.bindings.resolve(alias, among: workspace.connections.map { ($0.id, $0.profile.name) }) != connection
        {
            do {
                try await library.bind(alias, to: connection)
            } catch {
                problem = Problem(
                    title: String(
                        localized: "dashboard.couldntRememberTheConnection",
                        defaultValue: "Couldn't remember the connection"), message: error.localizedDescription)
            }
        }
        save(widget)
        return true
    }

    /// A builder for `draft`, opened by whoever is behind the current task: the user's button, or the dashboard's
    /// opening on behalf of whoever selected it (`DashboardsModel.openSelection`), which may be an agent.
    private func makeBuilder(_ draft: WidgetDraft) -> WidgetBuilderModel {
        let library = library
        let available = workspace.connections.map { ($0.id, $0.profile.name) }
        return WidgetBuilderModel(
            draft: draft, workspace: workspace, resolve: { library.bindings.resolve($0, among: available) },
            initiator: ConnectInitiator.current, clock: clock, now: now)
    }

    /// Drops this dashboard's Undo actions; called before it closes, because Undo must never reach a dashboard that
    /// isn't open (or write its old version over a newer one).
    public func discardUndo() {
        undoManager?.removeAllActions(withTarget: self)
    }

    /// Re-reads the file. When it changed outside Bison (a `git pull`, another editor), the dashboard shows the file's
    /// version: its Undo history is dropped (it describes the old one) and its widgets run again. Throws when the
    /// file can't be read.
    public func reloadFromDisk() async throws {
        await flush()
        let epoch = epoch
        let expected = revision
        let file = try await store.read(id)
        // An edit saved or being saved meanwhile is newer than what was read; its save checks the file itself.
        guard epoch == self.epoch, expected == revision, pendingSaves == 0, file.revision != expected else { return }
        replace(with: file.dashboard, revision: file.revision)
    }

    /// Shows `dashboard`, its file's version, and runs it unless `running` is false (then every widget waits for
    /// Refresh, the interval doesn't run it either, and nothing from the version shown before stays on screen).
    private func replace(with dashboard: Dashboard, revision: DashboardRevision, running: Bool = true) {
        epoch += 1
        discardUndo()
        let removed = Set(self.dashboard.widgets.map(\.id)).subtracting(dashboard.widgets.map(\.id))
        self.dashboard = dashboard
        self.revision = revision
        for id in removed { states[id] = nil }
        if running {
            // The file changed outside Bison: running it again is Bison's doing, not the user's, so its connects never
            // ask about a new SSH host key (CONN-16).
            ConnectInitiator.$current.withValue(.background) { run() }
        } else {
            cancel()
            states = [:]
            waitsForRefresh = true
        }
    }

    /// Applies `change`, saves the file and registers the inverse for Undo.
    private func edit(_ actionName: String, _ change: (inout Dashboard) -> Void) {
        let before = dashboard
        change(&dashboard)
        persist(before: before, actionName: actionName)
    }

    private func restore(_ snapshot: Dashboard, actionName: String) {
        let before = dashboard
        dashboard = snapshot
        persist(before: before, actionName: actionName)
        let removed = Set(before.widgets.map(\.id)).subtracting(snapshot.widgets.map(\.id))
        for id in removed { states[id] = nil }
        let added = Set(snapshot.widgets.map(\.id)).subtracting(before.widgets.map(\.id))
        if !added.isEmpty { run(added) }
    }

    private func persist(before: Dashboard, actionName: String) {
        if let undoManager {
            undoManager.registerUndo(withTarget: self) { model in
                MainActor.assumeIsolated { model.restore(before, actionName: actionName) }
            }
            undoManager.setActionName(actionName)
        }
        let dashboard = dashboard
        let store = store
        let id = id
        let epoch = epoch
        // An agent's call was checked against the version it edited, not against what a conflict finds on disk.
        let runsFileVersion = !editingForAgent
        // Saves run one after another, so the file always ends up with the latest edit; each one checks the file
        // still holds what the one before left, so a change made outside Bison is never overwritten.
        let previous = saving
        pendingSaves += 1
        saving = Task {
            await previous?.value
            defer { self.pendingSaves -= 1 }
            // The dashboard was replaced by its file's version since this edit: the edit isn't in it any more.
            guard epoch == self.epoch else { return }
            do {
                self.revision = try await store.save(dashboard, id: id, replacing: self.revision)
            } catch is DashboardFileChanged {
                await self.showFileVersion(running: runsFileVersion)
            } catch {
                self.problem = Problem(
                    title: String(
                        localized: "dashboard.couldntSaveTheDashboard", defaultValue: "Couldn't save the dashboard"),
                    message: error.localizedDescription)
            }
        }
    }

    /// A save found the file changed outside Bison: instead of overwriting it, the dashboard shows the file's version
    /// (and runs it, unless `running` is false) and says the change wasn't saved.
    private func showFileVersion(running: Bool) async {
        problem = Problem(
            title: String(localized: "dashboard.couldntSaveTheDashboard", defaultValue: "Couldn't save the dashboard"),
            message: String(
                localized: "dashboard.theFileChangedOutside",
                defaultValue:
                    "Its file changed outside Tallhorn, for example after a git pull. Tallhorn now shows that version."
            ))
        saveConflicts += 1
        // A file that can't be read now stays as shown: later saves find it changed too, until it's reloaded.
        if let file = try? await store.read(id) {
            replace(with: file.dashboard, revision: file.revision, running: running)
        }
    }

    /// Waits for pending saves (and ones queued meanwhile).
    public func flush() async {
        while let task = saving, pendingSaves > 0 { await task.value }
    }
}
