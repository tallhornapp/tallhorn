import BSONCore
import BisonDomain
import Foundation
import MCPCore
import MCPPolicy
import MCPWire

/// The number of documents a multi-document write was allowed to touch: the count shown in its approval prompt, or
/// the one the policy allowed without asking (MCP-21, MCP-25). It travels on the call's own annotations, so a write
/// is pinned to its own approval and never to another prompt's, and nothing outlives a denied request.
enum ApprovedAffectedCountKey: RequestAnnotationKey {
    typealias Value = Int64
}

/// The dashboard the policy found and checked for a call (DSH-07, MCP-02), as it checked it: its widgets and the
/// connections they run on. The dashboard tools act only on that one: a dashboard the policy didn't find (or that
/// agents couldn't see) is not found for the tool too, even if its file has appeared since; and the app shows and
/// changes it only while it's still this version, so a file changed in between never runs unchecked.
enum CheckedDashboardKey: RequestAnnotationKey {
    typealias Value = AppDashboard
}

/// Bison's permission model for agents (SPEC §6.2, §6.5, §6.6). Decides every `tools/call` before
/// any tool I/O, in this order:
///
/// 1. The global switch (MCP-01).
/// 2. The connection exists and is visible (Blocked looks exactly like unknown).
/// 3. The connection's effective level (production capped at Read unless unlocked, MCP-04) is at
///    least the tool's minimum.
/// 4. The database allowlist (MCP-02), `SafetyValidator` (MCP-25/30/31) and the redaction guard (MCP-03/34/36).
/// 5. The Show-in-app filtered-count rate limit (MCP-35).
/// 6. `ConfirmationPolicy` for writes (MCP-20), and the once-per-session prompt for running
///    queries in the app on production (MCP-37).
///
/// Arguments it can't parse are let through: the tool parses them the same way and fails with
/// `invalid_argument` before doing any I/O, which keeps honest typos out of the denial lockout.
public struct BisonPolicyEngine<C: Clock>: PolicyEngine where C.Duration == Duration {
    /// MCP-35: filtered counts at Show in app, per connection.
    public static var filteredCountsPerMinute: Int { 30 }
    /// How long "run queries on this production connection" lasts for a client without a session (stateless HTTP):
    /// such a client has no session to end, so the grant ends on its own (MCP-37).
    public static var statelessRunQueriesGrant: Duration { ApprovalLedger<C>.defaultSessionlessGrantDuration }

    let directory: any ConnectionDirectory
    let app: any AppController
    let sealer: CursorSealer
    let filteredCounts: RateLimiter<C>
    let savedQueries: (any SavedQueryStore)?

    public init(
        directory: any ConnectionDirectory, app: any AppController, sealer: CursorSealer, clock: C,
        savedQueries: (any SavedQueryStore)? = nil
    ) {
        self.savedQueries = savedQueries
        self.directory = directory
        self.app = app
        self.sealer = sealer
        self.filteredCounts = RateLimiter(limit: Self.filteredCountsPerMinute, per: .seconds(60), clock: clock)
    }

    public func decide(_ call: ToolCall, principal: Principal) async -> PolicyDecision {
        // Its lookups call into the app for the agent before the tool runs (the dashboards, the open tabs, the count
        // before a write): whatever they set off connects as the agent, as the tool does (`BisonTool.call`), and never
        // asks the user about an SSH server's key (CONN-16).
        await ConnectInitiator.$current.withValue(.agent) { await decideForAgent(call, principal: principal) }
    }

    private func decideForAgent(_ call: ToolCall, principal: Principal) async -> PolicyDecision {
        let settings = await directory.settings()
        guard settings.agentsEnabled else { return deny(BisonToolErrors.agentsDisabled) }
        let name = call.definition.name
        guard let spec = BisonTools.specs[name] else {
            return .deny(code: .denied, message: "\(name) isn't a Tallhorn tool.")
        }
        let arguments = ToolArguments(call.arguments)
        let globalRedactor = Redactor(patterns: Redactor.commonSecretPatterns + settings.redactionPatterns)

        switch name {
        case "list_connections", "list_open_tabs", "get_current_selection", "list_saved_queries", "list_dashboards":
            // Each lists only what visible connections allow (nothing at all when none is visible).
            return .allow(redactor: globalRedactor)
        case "open_dashboard":
            return await decideDashboard(arguments["id"], call: call, redactor: globalRedactor, runs: true)
        case "save_dashboard":
            // Creating shows an empty dashboard; changing one shows it, which runs its widgets (DSH-07, MCP-02).
            guard let id = arguments["id"] else { return .allow(redactor: globalRedactor) }
            return await decideDashboard(id, call: call, redactor: globalRedactor, runs: true)
        case "delete_dashboard":
            // Deleting runs nothing, so only the levels apply (DSH-07); the user always confirms.
            return await decideDashboard(
                arguments["id"], call: call, redactor: globalRedactor, runs: false, confirm: principal)
        case "save_dashboard_widget", "remove_dashboard_widget":
            return await decideDashboardWidget(
                name, arguments, call: call, settings: settings, redactor: globalRedactor, principal: principal)
        case "focus_tab", "close_tab":
            return await decideTab(name, arguments, settings: settings, principal: principal)
        case "get_more":
            return await decideGetMore(arguments, principal: principal, settings: settings)
        default:
            break
        }

        guard let id = arguments.raw["connection"]?.stringValue, let connection = await visible(id) else {
            return deny(BisonToolErrors.unknownConnection(arguments.raw["connection"]?.stringValue ?? ""))
        }
        if let minimum = spec.minimumLevel, connection.effectiveLevel < minimum {
            return deny(BisonToolErrors.insufficientLevel(connection, tool: name, needs: minimum))
        }
        if let database = arguments.raw["database"]?.stringValue {
            if RedactionGuard.isInternalDatabase(database) {
                return .deny(code: .denied, message: RedactionGuard.internalDatabaseMessage)
            }
            if !connection.allows(database: database) {
                return Self.denial(.database(database), connection: connection)
            }
        }
        let redactor = settings.redactor(for: connection)
        let operation: DatabaseOperation?
        do {
            if QueryTools.all.contains(where: { $0.0.name == name }) {
                operation = await queryToolOperation(name, arguments: arguments)
            } else {
                operation = try Self.operation(for: name, arguments: arguments, caps: settings.caps)
            }
        } catch {
            return .allow(redactor: redactor)
        }
        guard let operation else { return .allow(redactor: redactor) }
        if let denial = Self.allowlistDenial(operation, connection: connection) { return denial }

        switch spec.kind {
        case .readData:
            return decideRead(operation, connection: connection, settings: settings, redactor: redactor)
        case .write:
            return await decideWrite(
                operation, connection: connection, settings: settings, principal: principal, redactor: redactor,
                annotations: call.annotations)
        case .metadata, .appControl, .global:
            if let denial = Self.safety(operation, redactor: redactor) { return denial }
            if connection.effectiveLevel < .read, Self.revealsFilteredCount(name, operation, arguments),
                !filteredCounts.tryAcquire("count:\(connection.id)")
            {
                return .deny(
                    code: .limitExceeded,
                    message:
                        "Filtered counts on “\(connection.name)” are limited to \(Self.filteredCountsPerMinute) a "
                        + "minute at the show_in_app level. Wait a minute and try again.")
            }
            if Self.runsQueryInApp(name, arguments), connection.isProduction {
                return .confirm(
                    Self.runQueriesRequest(connection: connection, operation: operation, principal: principal),
                    redactor: redactor)
            }
            return .allow(redactor: redactor)
        }
    }

    // MARK: - Steps

    /// MCP-02 for an operation the agent sent: its database and every database a pipeline reads or writes
    /// (`$lookup`, `$graphLookup`, `$unionWith`, `$out`, `$merge`, at any depth) must be on the connection's list. A
    /// target that can't be worked out statically is refused rather than guessed.
    static func allowlistDenial(_ operation: DatabaseOperation, connection: AgentConnection) -> PolicyDecision? {
        DatabaseAllowlist.violation(operation, on: connection).map { denial($0, connection: connection) }
    }

    static func denial(_ violation: DatabaseAllowlist.Violation, connection: AgentConnection) -> PolicyDecision {
        .deny(code: .denied, message: DatabaseAllowlist.message(violation, connection: connection))
    }

    /// The operation a query tool's text amounts to (its own `text`, or a saved query's), so redaction and the
    /// forbidden-operator checks see exactly what would run. nil when there's nothing to check yet (the tool then
    /// reports the missing or invalid argument).
    private func queryToolOperation(_ name: String, arguments: ToolArguments) async -> DatabaseOperation? {
        var text = (arguments.raw["text"] ?? arguments.raw["query"])?.stringValue
        var savedCollection: MongoNamespace?
        if name == "run_saved_query" || (text == nil && arguments.raw["id"] != nil) {
            guard let id = arguments.raw["id"]?.stringValue.flatMap(UUID.init(uuidString:)),
                let query = try? await savedQueries?.all().first(where: { $0.id == id })
            else { return nil }
            text = query.text
            if case .collection(_, let namespace) = query.scope { savedCollection = namespace }
        }
        guard let text, let statement = try? QueryStatementParser.parse(text) else { return nil }
        // Without a database there's nothing to check: the tool says `database` is required, which isn't a denial
        // (and doesn't count towards the lockout).
        guard let database = savedCollection?.database ?? arguments.raw["database"]?.stringValue, !database.isEmpty
        else { return nil }
        let collection = savedCollection?.collection ?? arguments.raw["collection"]?.stringValue ?? ""
        return statement.operation(database: database, collection: collection)
    }

    /// Showing, changing or deleting a dashboard acts on every widget, so every connection the widgets resolve to
    /// must allow showing data in the app (DSH-07: every connection a call touches); unresolved aliases run nothing.
    /// When the call shows the dashboard (`runs`), no widget may use a database a connection's list excludes (MCP-02).
    /// Deleting also asks the user (`confirm`). A missing dashboard is left to the tool (not_found), and so is every
    /// dashboard while agents see no connection at all: they can't list any then, and mustn't learn which exist. The
    /// tool acts only on the dashboard checked here (`CheckedDashboardKey`).
    private func decideDashboard(
        _ id: String?, call: ToolCall, redactor: Redactor, runs: Bool, confirm principal: Principal? = nil
    ) async -> PolicyDecision {
        guard await seesAnyConnection(), let dashboard = await app.dashboards().first(where: { $0.id == id }) else {
            return .allow(redactor: redactor)
        }
        if let denial = await levelDenial(dashboard) { return denial }
        if runs, let denial = await widgetDatabaseDenial(dashboard) { return denial }
        call.annotations[CheckedDashboardKey.self] = dashboard
        guard let principal else { return .allow(redactor: redactor) }
        let count = dashboard.widgets.count
        // Titles needn't be unique (an agent can make a look-alike): the file is what's deleted, so the prompt names
        // it, and no other prompt shares its answer. A file whose name looks like another's (made outside Bison, or
        // synced in) is shown with its non-ASCII characters spelled out, next to the other's name.
        let lookAlikes = await app.dashboards().filter {
            $0.id != dashboard.id && DashboardNaming.skeleton($0.id) == DashboardNaming.skeleton(dashboard.id)
        }
        let file = "\(lookAlikes.isEmpty ? dashboard.id : Self.spelledOut(dashboard.id)).dashboard.json"
        var summary =
            "\(principal.displayName) wants to move “\(file)” (\(count == 1 ? "1 widget" : "\(count) widgets")) "
            + "to the Trash. If it's in a shared folder, the file goes for everyone who syncs it."
        if let other = lookAlikes.first {
            summary +=
                " Another dashboard's file looks the same: “\(Self.spelledOut(other.id)).dashboard.json”. Check which one "
                + "this is before allowing."
        }
        // One line per widget title: an agent's title can't add lines that read like another operation.
        let titles = dashboard.widgets.map { $0.widget.title.split(whereSeparator: \.isNewline).joined(separator: " ") }
        return .confirm(
            ConfirmationRequest(
                title: "Allow \(principal.clientName) to delete the dashboard “\(dashboard.title)”?",
                summary: summary,
                detail: (["Widgets in this dashboard:"] + titles.map { "• \($0)" }).joined(separator: "\n"),
                waitingMessage: "Waiting for approval in Tallhorn…", subject: dashboard.title,
                subjectLabel: String(localized: "bisonPolicyEngine.dashboard", defaultValue: "Dashboard"),
                location: file, locationLabel: String(localized: "bisonPolicyEngine.file", defaultValue: "File"),
                coalesces: false, isDestructive: true),
            redactor: redactor)
    }

    /// `name` with every non-ASCII character as ‹U+XXXX›, so two names that look alike read differently.
    static func spelledOut(_ name: String) -> String {
        name.unicodeScalars.map { $0.isASCII ? String($0) : String(format: "‹U+%04X›", $0.value) }.joined()
    }

    /// Whether agents can see any connection. With none, dashboards don't exist for them (`list_dashboards` lists
    /// none), so a dashboard tool answers as for one that doesn't exist.
    private func seesAnyConnection() async -> Bool {
        await directory.connections().contains(where: \.isVisible)
    }

    /// The first connection a widget of `dashboard` runs on that doesn't allow showing data in Bison (DSH-07).
    private func levelDenial(_ dashboard: AppDashboard) async -> PolicyDecision? {
        for connectionID in Set(dashboard.widgets.compactMap(\.connectionID)) {
            if let denial = await dashboardDenial(connectionID, title: dashboard.title) { return denial }
        }
        return nil
    }

    /// The first widget in `dashboard` that uses a database its connection's list excludes (MCP-02), checked by
    /// everything the widget's query or build runs. These are the user's widgets: the denial names neither the
    /// database nor, unless agents can see it, the connection.
    private func widgetDatabaseDenial(_ dashboard: AppDashboard) async -> PolicyDecision? {
        for entry in dashboard.widgets {
            guard let source = entry.widget.source, let operation = DatabaseAllowlist.operation(of: source),
                let id = entry.connectionID, let connection = await directory.connection(id),
                DatabaseAllowlist.violation(operation, on: connection) != nil
            else { continue }
            let on = connection.isVisible ? " on “\(connection.name)”" : ""
            return .deny(
                code: .denied,
                message: "“\(dashboard.title)” has a widget that uses a database agents may not use\(on). Ask the user "
                    + "to open or change it.")
        }
        return nil
    }

    /// A widget an agent puts on `connection` names it by its name (DSH-02), and agents never change what a name means
    /// on this Mac: that's the user's choice, and it would move every widget with that name, in every dashboard,
    /// without the user seeing it. So the name must already mean `connection` for every widget in `dashboards` that
    /// uses it (they share one meaning; none of them may mean another connection, or none). The app checks the same
    /// again just before it saves the widget, which also covers names no widget uses yet. The denial names no other
    /// connection and no database.
    private func nameDenial(_ connection: AgentConnection, in dashboards: [AppDashboard]) -> PolicyDecision? {
        let widgets = dashboards.flatMap(\.widgets).filter { $0.widget.source?.connection == connection.name }
        guard widgets.contains(where: { $0.connectionID != connection.id }) else { return nil }
        return .deny(code: .denied, message: DashboardRefusal.nameMeansAnotherConnection(connection.name))
    }

    /// Adding, changing or removing a widget: the connection it runs on now and the one it's moved to (if any) must
    /// both allow showing data in the app, and its query gets the same checks as the other query tools. Both show the
    /// dashboard, which runs every widget, so every widget's connection must allow showing data in the app (DSH-07)
    /// and none may use a database a connection's list excludes (MCP-02). A widget put on a connection names it, and
    /// that name must already mean that connection on this Mac (`nameDenial`): no other widget moves. A widget whose
    /// name means no connection here runs nowhere: what it reads is the user's to set when they choose its connection,
    /// unless the call puts it on one. A query an agent writes for a production connection asks like `show_query`
    /// (MCP-37).
    private func decideDashboardWidget(
        _ name: String, _ arguments: ToolArguments, call: ToolCall, settings: AgentSettings, redactor global: Redactor,
        principal: Principal
    ) async -> PolicyDecision {
        var dashboards: [AppDashboard] = []
        var dashboard: AppDashboard?
        var existing: AppDashboard.Widget?
        // While agents see no connection, dashboards don't exist for them: the tool says not_found.
        if arguments["dashboard"] != nil || arguments["connection"] != nil, await seesAnyConnection() {
            dashboards = await app.dashboards()
            dashboard = dashboards.first { $0.id == arguments["dashboard"] }
            existing = arguments["widget"].flatMap { widgetID in dashboard?.widgets.first { $0.widget.id == widgetID } }
        }
        if let current = existing?.connectionID,
            let denial = await dashboardDenial(current, title: dashboard?.title ?? "")
        {
            return denial
        }
        // A text widget names no connection and runs nothing.
        let type = arguments["type"] ?? existing.map { DashboardTools.typeName($0.widget.kind) }
        var target: AgentConnection?
        if let id = arguments["connection"] {
            guard let connection = await visible(id) else { return deny(BisonToolErrors.unknownConnection(id)) }
            guard connection.effectiveLevel >= .showInApp else {
                return deny(BisonToolErrors.insufficientLevel(connection, tool: name, needs: .showInApp))
            }
            if type != "text", let denial = nameDenial(connection, in: dashboards) { return denial }
            target = connection
        } else if let current = existing?.connectionID {
            target = await visible(current)
        } else if existing?.widget.source != nil, Self.changesSource(arguments) {
            return .deny(code: .denied, message: DashboardRefusal.runsNowhere)
        }
        let redactor = target.map { settings.redactor(for: $0) } ?? global
        if name == "save_dashboard_widget",
            let denial = widgetDenial(arguments, existing: existing?.widget.source, target: target, redactor: redactor)
        {
            return denial
        }
        if let dashboard {
            if let denial = await levelDenial(dashboard) { return denial }
            if let denial = await widgetDatabaseDenial(dashboard) { return denial }
            call.annotations[CheckedDashboardKey.self] = dashboard
        }
        // A query an agent writes for a production connection, or puts on one, runs there in Bison: it asks once per
        // client session, sharing show_query's grant. The user's "Run on …" covers their own widgets, not this (DSH-05).
        if name == "save_dashboard_widget", type != "text", let target, target.isProduction,
            existing == nil || Self.changesSource(arguments),
            let operation = Self.widgetOperation(arguments, existing: existing?.widget.source)
        {
            return .confirm(
                Self.runQueriesRequest(connection: target, operation: operation, principal: principal),
                redactor: redactor)
        }
        return .allow(redactor: redactor)
    }

    /// Whether `save_dashboard_widget`'s arguments change what a widget reads, or where: its source (DSH-03).
    static func changesSource(_ arguments: ToolArguments) -> Bool {
        ["connection", "database", "collection", "query", "build", "limit"].contains { arguments.raw[$0] != nil }
    }

    /// What a widget runs after `save_dashboard_widget`: the new build, the new query, or the widget's own, on the
    /// database and collection passed or its own. nil when that's incomplete or invalid (the tool says why). Names are
    /// read as the tool keeps them (trimmed), so `"local\n"` is checked as `local`, the database the widget would use.
    static func widgetOperation(_ arguments: ToolArguments, existing source: DataSource?) -> DatabaseOperation? {
        guard let database = DashboardTools.trimmedArgument("database", in: arguments, current: source?.database),
            !database.isEmpty
        else { return nil }
        let build = (try? DashboardTools.build(arguments)) ?? nil
        return DatabaseAllowlist.operation(
            database: database,
            collection: DashboardTools.trimmedArgument("collection", in: arguments, current: source?.collection),
            chart: build ?? (arguments["query"] == nil ? source?.chart : nil),
            query: arguments["query"] ?? source?.query)
    }

    /// The widget as it will be after `save_dashboard_widget` (the new build, the new query, or the widget's own)
    /// checked like a query tool's statement. nil when it's fine, or incomplete (the tool reports what's missing).
    private func widgetDenial(
        _ arguments: ToolArguments, existing source: DataSource?, target: AgentConnection?, redactor: Redactor
    ) -> PolicyDecision? {
        guard let operation = Self.widgetOperation(arguments, existing: source) else { return nil }
        // The database the agent passed, as the widget keeps it; nil when it passed none.
        let passed = arguments["database"] == nil ? nil : operation.database
        // The list comes first: the safety checks' messages name the namespaces a pipeline writes to.
        guard let target, let violation = DatabaseAllowlist.violation(operation, on: target) else {
            return Self.safety(operation, redactor: redactor)
        }
        // Report the real reason when it's something the agent sent: the database it passed, a target its own query
        // or build names, or a target that can't be resolved in its own pipeline. Anything else is the user's widget.
        // The widget's own database, when the agent didn't pass one, is never named back, even if the agent's query
        // names it too: that would confirm a guess at a database it may not see.
        let authored = arguments["query"] != nil || arguments["build"] != nil
        let named: Bool
        switch violation {
        case .database(let culprit):
            let inherited = passed == nil ? operation.database : nil
            named =
                culprit == passed
                || (authored && culprit != inherited
                    && DatabaseAllowlist.namedDatabases(in: operation).contains(culprit))
        case .unresolved:
            named = authored
        }
        if named { return Self.denial(violation, connection: target) }
        return .deny(
            code: .denied,
            message: "This widget uses a database agents may not use on “\(target.name)”. Ask the user to change it.")
    }

    private func dashboardDenial(_ connectionID: String, title: String) async -> PolicyDecision? {
        if let connection = await visible(connectionID), connection.effectiveLevel >= .showInApp { return nil }
        return .deny(
            code: .denied,
            message:
                "“\(title)” uses a connection that agents can't show in Tallhorn. Ask the user to change it, or to raise "
                + "that connection's agent level in Settings ▸ Agents.")
    }

    private func visible(_ id: String) async -> AgentConnection? {
        guard let connection = await directory.connection(id), connection.isVisible else { return nil }
        return connection
    }

    /// Focusing or closing a tab on a connection (and database) agents may see. Closing a tab with unsaved work asks
    /// the user first (SPEC §6.4); a refusal is user_rejected and nothing is lost.
    private func decideTab(_ name: String, _ arguments: ToolArguments, settings: AgentSettings, principal: Principal)
        async -> PolicyDecision
    {
        let id = arguments.raw["tab_id"]?.stringValue ?? ""
        guard let tab = await app.openTabs().first(where: { $0.id == id }),
            let connection = await visible(tab.connectionID),
            tab.namespace.map({ connection.allows(database: $0.database) }) ?? true
        else {
            return .deny(
                code: .notFound, message: "No open tab with id “\(id)”. Call list_open_tabs to see the open tabs.")
        }
        let redactor = settings.redactor(for: connection)
        guard name == "close_tab", tab.hasUnsavedChanges else { return .allow(redactor: redactor) }
        return .confirm(
            ConfirmationRequest(
                title: "Allow \(principal.clientName) to close “\(tab.title)” and discard your unsaved changes?",
                summary:
                    "\(principal.displayName) wants to close a tab on “\(connection.name)” that has changes you haven't "
                    + "saved, or a write waiting for your confirmation. Closing it discards them.",
                waitingMessage: "Waiting for approval in Tallhorn…", subject: connection.name,
                location: tab.namespace?.description, coalesces: false, isDestructive: true),
            redactor: redactor)
    }

    private func decideGetMore(_ arguments: ToolArguments, principal: Principal, settings: AgentSettings) async
        -> PolicyDecision
    {
        let token = arguments.raw["next_cursor"]?.stringValue ?? ""
        let state: CursorState
        switch sealer.open(token, principalKey: principal.key) {
        case .forged:
            return .deny(
                code: .invalidArgument, message: "`next_cursor` isn't a cursor this client received from Tallhorn.")
        case .expired(let expired): state = expired
        case .valid(let valid): state = valid
        }
        guard let connection = await visible(state.connection) else {
            return deny(BisonToolErrors.unknownConnection(state.connection))
        }
        guard connection.effectiveLevel >= .read else {
            return deny(BisonToolErrors.insufficientLevel(connection, tool: "get_more", needs: .read))
        }
        let redactor = settings.redactor(for: connection)
        let operation: DatabaseOperation
        do {
            switch state.kind {
            case .find:
                let query = try state.findQuery()
                operation = .find(state.namespace, filter: query.filter, projection: query.projection, sort: query.sort)
            case .aggregate:
                operation = .aggregate(state.namespace, pipeline: try state.stages())
            }
        } catch {
            return .allow(redactor: redactor)
        }
        // The list may have changed since the cursor was issued.
        if let denial = Self.allowlistDenial(operation, connection: connection) { return denial }
        return decideRead(operation, connection: connection, settings: settings, redactor: redactor)
    }

    private func decideRead(
        _ operation: DatabaseOperation, connection: AgentConnection, settings: AgentSettings, redactor: Redactor
    ) -> PolicyDecision {
        if let denial = Self.safety(operation, redactor: redactor) { return denial }
        switch settings.confirmationPolicy.decide(
            operation, connection: connection.safetyFlags, actor: .agent(clientName: ""))
        {
        case .deny(let denial): return Self.deny(denial)
        default: return .allow(redactor: redactor)
        }
    }

    private func decideWrite(
        _ operation: DatabaseOperation, connection: AgentConnection, settings: AgentSettings, principal: Principal,
        redactor: Redactor, annotations: RequestAnnotations
    ) async -> PolicyDecision {
        if let problem = RedactionGuard.check(operation, redactor: redactor) {
            return .deny(code: .invalidArgument, message: problem)
        }
        let policy = settings.confirmationPolicy
        let actor = OperationActor.agent(clientName: principal.displayName)
        // A cheap first pass refuses unsafe or disallowed writes before any count runs.
        if case .deny(let denial) = policy.decide(operation, connection: connection.safetyFlags, actor: actor) {
            return Self.deny(denial)
        }
        // An upsert the connection can't run is refused now, not after the user approved it.
        if Self.isUpsert(operation), let client = try? await directory.client(for: connection.id),
            !(client is any UpsertingDatabaseClient)
        {
            return .deny(code: .invalidArgument, message: DataTools.upsertUnavailable)
        }
        let limit = policy.agentAffectedDocumentLimit
        let affected = await affectedCount(operation, connection: connection, settings: settings, limit: limit)
        if affected == nil, Self.isFilterWrite(operation) {
            // Fail closed: an uncounted filter write could touch any number of documents (MCP-25).
            return .deny(
                code: .limitExceeded,
                message: "Tallhorn couldn't count the documents this would affect, so it won't run it. "
                    + "Use a simpler filter (plain equality or ranges) and try again.")
        }
        if let affected, affected > limit {
            // The count stops one past the limit, so it says only that more match.
            return .deny(
                code: .limitExceeded,
                message: "This would affect more than \(limit) documents; agents are limited to \(limit) per call.")
        }
        // An insert into a capped collection removes its oldest documents once it's full (MCP-21); so may an upsert.
        let capped: CappedTarget? =
            if let namespace = operation.namespace, Self.inserts(operation) {
                await cappedTarget(namespace, connection: connection, settings: settings)
            } else { nil }
        // A multi-document write whose filter matches the whole collection, decided from the data: no list of filter
        // shapes can recognize every filter that matches everything (MCP-25).
        let wholeCollection =
            if let affected, Self.isMultiWrite(operation) {
                await matchesWholeCollection(operation, affected: affected, connection: connection, settings: settings)
            } else { false }
        let decision = policy.decide(
            operation, connection: connection.safetyFlags, actor: actor, affectedCount: affected)
        if case .deny(let denial) = decision { return Self.deny(denial) }
        // The count this request was decided (and, if it asks, shown) with; the tool pins the write to it, a
        // single-document write's too (one approved for no document touches none).
        if let affected, Self.isFilterWrite(operation) { annotations[ApprovedAffectedCountKey.self] = affected }
        let summary: ConfirmationSummary
        switch decision {
        case .confirm(let asked), .typedConfirm(let asked, _):
            summary = asked
        case .allow, .deny:
            // It may lose documents the agent never named, or empty the collection: asked whatever the setting.
            guard wholeCollection || (capped.map { $0 != .notCapped } ?? false) else {
                return .allow(redactor: redactor)
            }
            summary = policy.summary(
                for: operation, connection: connection.safetyFlags, actor: actor, affectedCount: affected)
        }
        return .confirm(
            Self.writeRequest(
                summary, connection: connection, principal: principal, upserts: Self.isUpsert(operation),
                capped: capped, wholeCollection: wholeCollection),
            redactor: redactor)
    }

    /// Whether `operation` may add a document: an insert, or an upsert.
    static func inserts(_ operation: DatabaseOperation) -> Bool {
        if case .insert = operation { return true }
        return isUpsert(operation)
    }

    /// Whether the `affected` documents a write's filter matched are every document in its collection, counted the
    /// same way (stopping one past `affected`). A count that fails counts as the whole collection (fail closed).
    private func matchesWholeCollection(
        _ operation: DatabaseOperation, affected: Int64, connection: AgentConnection, settings: AgentSettings
    ) async -> Bool {
        guard affected > 0, let namespace = operation.namespace else { return false }
        guard let client = try? await directory.client(for: connection.id),
            let results = try? await client.aggregate(
                Self.countPipeline([:], upTo: affected + 1), in: namespace,
                options: AggregateOptions(maxTimeMS: settings.caps.maxTimeMS))
        else { return true }
        let total = results.first.flatMap { Self.integer($0["n"]) } ?? 0
        return total <= affected
    }

    /// Whether an insert's target is a capped collection, from `listCollections`.
    enum CappedTarget: Hashable, Sendable {
        case notCapped, capped
        /// The lookup failed: treated like a capped collection (fail closed).
        case unknown
    }

    private func cappedTarget(_ namespace: MongoNamespace, connection: AgentConnection, settings: AgentSettings)
        async -> CappedTarget
    {
        guard let client = try? await directory.client(for: connection.id),
            let collections = try? await client.listCollections(
                in: namespace.database, maxTimeMS: settings.caps.maxTimeMS)
        else { return .unknown }
        // Byte for byte, as the server compares names. A collection that isn't there yet is created uncapped.
        let name = Array(namespace.collection.utf8)
        let target = collections.first { Array($0.name.utf8) == name }
        return target?.properties.isCapped == true ? .capped : .notCapped
    }

    /// Documents a filtered write would touch, from a count run first (MCP-21); nil when unknown. The count stops one
    /// past `limit` (a single-document write's at 1): all that matters is whether more match than may be touched, and
    /// a filter matching millions isn't scanned to the end for that.
    private func affectedCount(
        _ operation: DatabaseOperation, connection: AgentConnection, settings: AgentSettings, limit: Int64
    ) async -> Int64? {
        let filter: BSONDocument
        let multi: Bool
        switch operation {
        case .update(_, let value, _, let isMulti, _):
            filter = value
            multi = isMulti
        case .delete(_, let value, let isMulti):
            filter = value
            multi = isMulti
        default:
            return nil
        }
        guard let namespace = operation.namespace,
            let client = try? await directory.client(for: connection.id),
            let results = try? await client.aggregate(
                Self.countPipeline(filter, upTo: multi ? limit + 1 : 1), in: namespace,
                options: AggregateOptions(maxTimeMS: settings.caps.maxTimeMS))
        else { return nil }
        // No group at all: nothing matched.
        guard let group = results.first else { return 0 }
        return Self.integer(group["n"])
    }

    /// `countDocuments` as the driver runs it (`$match` then `$group`), stopping after `cap` matches.
    static func countPipeline(_ filter: BSONDocument, upTo cap: Int64) -> [BSONDocument] {
        [
            ["$match": .document(filter)], ["$limit": .int64(cap)],
            ["$group": ["_id": 1, "n": ["$sum": 1]]],
        ]
    }

    /// A count the server returned: an integer, or a double that holds one.
    static func integer(_ value: BSONValue?) -> Int64? {
        switch value {
        case .int32(let number)?: Int64(number)
        case .int64(let number)?: number
        case .double(let number)?: Int64(exactly: number)
        default: nil
        }
    }

    // MARK: - Pure helpers

    static func isMultiWrite(_ operation: DatabaseOperation) -> Bool {
        switch operation {
        case .update(_, _, _, let multi, _), .delete(_, _, let multi): multi
        default: false
        }
    }

    static func isFilterWrite(_ operation: DatabaseOperation) -> Bool {
        switch operation {
        case .update, .delete: true
        default: false
        }
    }

    /// The database operation a tool call amounts to, or nil when it has none to check.
    static func operation(for name: String, arguments: ToolArguments, caps: ResultCaps) throws(ToolFailure)
        -> DatabaseOperation?
    {
        switch name {
        case "count":
            return .count(try arguments.namespace(), filter: try arguments.document("filter") ?? [:])
        case "find":
            return .find(
                try arguments.namespace(), filter: try arguments.document("filter") ?? [:],
                projection: try arguments.document("projection"), sort: try arguments.sort("sort"))
        case "aggregate":
            return .aggregate(try arguments.namespace(), pipeline: try arguments.pipeline("pipeline") ?? [])
        case "distinct":
            return .distinct(
                try arguments.namespace(), field: try QueryArguments.fieldPath(arguments.string("field")),
                filter: try arguments.document("filter") ?? [:])
        case "explain", "show_query", "show_explain":
            return QueryArguments.operation(
                try QueryArguments.appQuery(arguments, caps: caps), namespace: try arguments.namespace())
        case "show_document":
            // Only an exact `_id` is looked up; the tool and the app refuse the rest before any I/O, so it's left to
            // them, and neither asks (MCP-37) nor counts (MCP-35).
            let id = try arguments.value("id")
            guard isExactIdentifier(id) else {
                throw ToolFailure(.invalidArgument, "`id` must be a document's exact _id.")
            }
            // Its `found` says whether an `_id` exists: a filtered count of 0 or 1 (MCP-35).
            return .find(try arguments.namespace(), filter: ["_id": ["$eq": id]])
        case "open_pipeline_in_builder":
            return .aggregate(try arguments.namespace(), pipeline: try arguments.pipeline("pipeline") ?? [])
        case "get_schema", "list_indexes", "open_collection":
            // Sampling reads documents, index definitions describe the collection, and opening one shows its
            // documents in the app (where a selection can be shared): check the namespace like a find, so `system.*`
            // collections stay out of reach (MCP-36).
            return .find(try arguments.namespace(), filter: [:])
        case "insert_documents":
            return .insert(try arguments.namespace(), documents: try QueryArguments.documents(arguments))
        case "update_documents":
            let request = try QueryArguments.update(arguments)
            return .update(
                try arguments.namespace(), filter: request.filter, update: .document(request.update),
                multi: request.multi, upsert: request.upsert)
        case "delete_documents":
            return .delete(
                try arguments.namespace(), filter: try arguments.document("filter") ?? [:],
                multi: arguments.bool("multi", default: false))
        default:
            return nil
        }
    }

    /// An `_id` `show_document` looks up: never a regex, an array or `undefined`, and no `$` key at any depth. The tool
    /// (`hasOperator`) and the app (`WorkspaceAppDriver.isExactIdentifier`) refuse the rest.
    static func isExactIdentifier(_ value: BSONValue) -> Bool {
        switch value {
        case .regex, .array, .undefined: false
        default: !hasOperator(value)
        }
    }

    /// Blocking `SafetyValidator` findings and redaction-guard problems, as a denial.
    static func safety(_ operation: DatabaseOperation, redactor: Redactor) -> PolicyDecision? {
        let blocking = SafetyValidator.validate(operation, actor: .agent(clientName: "")).filter {
            $0.severity == .block
        }
        if !blocking.isEmpty {
            return .deny(code: .invalidArgument, message: blocking.map(\.message).joined(separator: " "))
        }
        if let problem = RedactionGuard.check(operation, redactor: redactor) {
            return .deny(code: .invalidArgument, message: problem)
        }
        return nil
    }

    /// Show-in-app calls whose bucketed count depends on a filter (MCP-35): `count`, `explain`, queries run in the app
    /// (`show_query`, `open_query_in_builder` with `run`), and `show_document`, whose `found` tells whether an `_id`
    /// exists.
    static func revealsFilteredCount(_ name: String, _ operation: DatabaseOperation, _ arguments: ToolArguments)
        -> Bool
    {
        switch name {
        case "count", "explain", "show_document": break
        case "show_query": guard arguments.bool("execute", default: true) else { return false }
        case "open_query_in_builder": guard arguments.bool("run", default: false) else { return false }
        default: return false
        }
        switch operation {
        case .count(_, let filter), .find(_, let filter, _, _), .distinct(_, _, let filter): return !filter.isEmpty
        case .aggregate(_, let pipeline, _): return !pipeline.isEmpty
        default: return false
        }
    }

    /// App-control calls that run a query in Bison (MCP-37). `show_document` looks its `_id` up on the server, so on
    /// production it asks like the others, and shares their grant. Dashboards aren't here: their production widgets
    /// wait for the user in the dashboard (DSH-05).
    static func runsQueryInApp(_ name: String, _ arguments: ToolArguments) -> Bool {
        switch name {
        case "show_query": arguments.bool("execute", default: true)
        case "open_query_in_builder": arguments.bool("run", default: false)
        case "show_explain", "open_pipeline_in_builder", "show_document": true
        default: false
        }
    }

    /// "Run queries on this production connection": for the rest of a legacy client's session, or, for a stateless
    /// client (which has no session to end), for `statelessRunQueriesGrant` and that client only.
    static func runQueriesRequest(connection: AgentConnection, operation: DatabaseOperation, principal: Principal)
        -> ConfirmationRequest
    {
        let lasting: String
        let options: [ConfirmationRequest.GrantOption]
        if principal.sessionID == nil {
            let minutes = Int(statelessRunQueriesGrant.components.seconds / 60)
            lasting = "Allowing covers this client for the next \(minutes) minutes."
            options = [.timed(statelessRunQueriesGrant)]
        } else {
            lasting = "Allowing covers the rest of this client's session."
            options = [.session]
        }
        return ConfirmationRequest(
            title: "Allow \(principal.clientName) to run queries in Tallhorn on \(connection.name)?",
            summary:
                "\(principal.displayName) wants to run a query on the production connection “\(connection.name)” "
                + "and show the results in Tallhorn. \(lasting)",
            detail: ConfirmationPolicy.render(operation), grantScope: "run-queries:\(connection.id)",
            grantOptions: options, waitingMessage: "Waiting for approval in Tallhorn…",
            subject: connection.name, subjectTag: ConfirmationRequest.Tag("Production", tone: .critical),
            location: operation.namespace?.description)
    }

    static func isUpsert(_ operation: DatabaseOperation) -> Bool {
        if case .update(_, _, _, _, true) = operation { return true }
        return false
    }

    /// "About 3 documents"; an upsert that matches nothing inserts one instead.
    static func impact(_ affected: Int64, upserts: Bool) -> String {
        switch (affected, upserts) {
        case (0, true): "No documents match, so 1 document will be inserted"
        case (1, _): "About 1 document"
        default: "About \(affected) documents"
        }
    }

    static func writeRequest(
        _ summary: ConfirmationSummary, connection: AgentConnection, principal: Principal, upserts: Bool = false,
        capped: CappedTarget? = nil, wholeCollection: Bool = false
    ) -> ConfirmationRequest {
        let action = summary.title.prefix(1).lowercased() + summary.title.dropFirst()
        // One wording for the impact row and the summary line.
        let effect = summary.affectedCount.map { Self.impact($0, upserts: upserts) }
        var context = connection.name
        if let label = summary.environmentLabel { context += " (\(label))" }
        if let namespace = summary.namespace { context += " · \(namespace)" }
        if let effect { context += " · \(effect)" }
        // An insert that may remove documents (a capped collection's oldest) is approved each time, never by a grant.
        let removesOldest = capped.map { $0 != .notCapped } ?? false
        var text = "\(principal.displayName) · \(context)"
        if let warning = capped.flatMap(Self.cappedWarning) { text += ". " + warning }
        let everyDocument = String(
            localized: "safetyValidator.theFilterMatchesEvery",
            defaultValue: "The filter matches every document in the collection.")
        // Said once: the static check may have found it already.
        if wholeCollection, !summary.warnings.contains(where: { $0.code == .emptyFilterWrite }) {
            text += ". " + everyDocument
        }
        // Timed grants never apply on production: every production write is confirmed (MCP-04).
        let grantable = summary.allowsTemporaryGrant && !connection.isProduction && !removesOldest
        return ConfirmationRequest(
            title: "Allow \(principal.clientName) to \(action)?",
            summary: text, detail: summary.operationText,
            grantScope: grantable ? "insert:\(connection.id)" : nil,
            grantOptions: grantable ? [.timed(.seconds(15 * 60))] : [],
            waitingMessage: "Waiting for approval in Tallhorn…",
            subject: connection.name, subjectTag: tag(summary.environment, label: summary.environmentLabel),
            location: summary.namespace?.description, impact: effect, coalesces: false,
            // Deletes, drops and inserts that remove documents: Allow is drawn as destructive and arms after a moment,
            // in the panel only (QA F-M22-2).
            isDestructive: summary.isDestructive || removesOldest)
    }

    /// What an insert into `capped` may lose, for its approval's summary (which always shows); nil when nothing.
    static func cappedWarning(_ capped: CappedTarget) -> String? {
        switch capped {
        case .notCapped:
            nil
        case .capped:
            String(
                localized: "bisonPolicyEngine.cappedInsert",
                defaultValue:
                    "This is a capped collection: once it's full, each document inserted removes its oldest one for good."
            )
        case .unknown:
            String(
                localized: "bisonPolicyEngine.cappedInsertUnchecked",
                defaultValue:
                    "Tallhorn couldn't check whether this is a capped collection. If it is, each document inserted once it's full removes its oldest one for good."
            )
        }
    }

    /// The environment as the approval panel's tag; nil when the connection has none.
    static func tag(_ environment: ConnectionEnvironment, label: String?) -> ConfirmationRequest.Tag? {
        guard let label else { return nil }
        let tone: ConfirmationRequest.Tag.Tone =
            switch environment {
            case .production: .critical
            case .staging: .caution
            case .development: .positive
            case .none: .neutral
            }
        return ConfirmationRequest.Tag(label, tone: tone)
    }

    static func deny(_ denial: ConfirmationDenial) -> PolicyDecision {
        let code: ToolErrorCode =
            switch denial.code {
            case .unsafeOperation: .invalidArgument
            case .tooManyAffectedDocuments: .limitExceeded
            case .readOnlyConnection, .insufficientAgentLevel: .denied
            }
        return .deny(code: code, message: denial.message)
    }

    private func deny(_ failure: ToolFailure) -> PolicyDecision {
        .deny(code: failure.code, message: failure.message)
    }
}
