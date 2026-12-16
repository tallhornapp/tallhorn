import BSONCore
import BisonDomain
import Foundation
import MCPCore
import MCPPolicy
import MCPWire

/// App-control tools (SPEC §6.4, second table). They act on Bison's UI and return handles and
/// summaries, never documents (except `get_current_selection` at Read+ with sharing on).
enum AppControlTools {
    static var all: [(ToolDefinition, BisonTool.Body)] {
        [
            (openConnectionDefinition, openConnection),
            (openCollectionDefinition, openCollection),
            (showQueryDefinition, showQuery),
            (showDocumentDefinition, showDocument),
            (showExplainDefinition, showExplain),
            (openPipelineDefinition, openPipelineInBuilder),
            (listOpenTabsDefinition, listOpenTabs),
            (focusTabDefinition, focusTab),
            (closeTabDefinition, closeTab),
            (currentSelectionDefinition, currentSelection),
        ]
    }

    static let navigation = ToolAnnotations(
        readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false)

    // MARK: - open_connection

    static let openConnectionDefinition = ToolDefinition(
        name: "open_connection", title: "Open connection in Tallhorn",
        description:
            "Opens (or focuses) the connection's workspace window in Tallhorn and connects. Returns the window id "
            + "and whether it connected.",
        inputSchema: .object(
            ["connection": Schemas.connection, "activate": Schemas.activate], required: ["connection"]),
        outputSchema: Schemas.output([
            "window_id": .string(), "connected": .boolean(), "activated": .boolean(), "link": .string(),
        ]),
        annotations: navigation)

    static let openConnection: BisonTool.Body = { (invocation) throws(ToolFailure) in
        let connection = try await invocation.connection()
        invocation.annotate(connection: connection.id)
        let activate = activation(invocation)
        let outcome = try await perform(invocation, connection) { app throws(AppControlError) in
            try await app.openConnection(connection.id, activate: activate)
        }
        return .structured([
            "window_id": .string(outcome.windowID), "connected": .bool(outcome.connected),
            "activated": .bool(outcome.activated),
            "link": .string(link(query: ["connection": connection.id], path: "open")),
        ])
    }

    // MARK: - open_collection

    static let openCollectionDefinition = ToolDefinition(
        name: "open_collection", title: "Open collection in Tallhorn",
        description:
            "Opens a collection in Tallhorn on its Documents, Aggregation or Indexes section. The data stays in "
            + "Tallhorn; you get the tab id.",
        inputSchema: .object(
            [
                "connection": Schemas.connection, "database": Schemas.database, "collection": Schemas.collection,
                "view": .string(
                    description: "Which view to show (default documents).",
                    enum: CollectionView.allCases.map(\.rawValue)),
                "activate": Schemas.activate,
            ], required: ["connection", "database", "collection"]),
        outputSchema: Schemas.output(Schemas.tabOutput),
        annotations: navigation)

    static let openCollection: BisonTool.Body = { (invocation) throws(ToolFailure) in
        let connection = try await invocation.connection()
        let namespace = try invocation.arguments.namespace()
        invocation.annotate(connection: connection.id, namespace: namespace)
        // The schema's `enum` already refused any other view, so an unknown one never reaches this.
        let view = invocation.arguments.optionalString("view").flatMap(CollectionView.init(rawValue:)) ?? .documents
        let activate = activation(invocation)
        let tab = try await perform(invocation, connection) { app throws(AppControlError) in
            try await app.openCollection(connection.id, namespace: namespace, view: view, activate: activate)
        }
        return .structured(.object(tabObject(tab)))
    }

    // MARK: - show_query

    static let showQueryDefinition = ToolDefinition(
        name: "show_query", title: "Show query in Tallhorn",
        description:
            "Opens a tab in Tallhorn with a find query (Collection tab) or a pipeline (Aggregation tab) filled in "
            + "and, when `execute` is true (the default), runs it so the user sees the results. You get the tab "
            + "id, the match count (a bucket like \"10–99\" at show_in_app), the duration and a plan summary; "
            + "never the documents. Works at show_in_app. On production connections Tallhorn asks the user once "
            + "per session before running queries. Pass exactly one of `find` or `pipeline`.",
        inputSchema: .object(
            [
                "connection": Schemas.connection, "database": Schemas.database, "collection": Schemas.collection,
                "find": Schemas.findSpec, "pipeline": Schemas.pipeline,
                "execute": .boolean(description: "Run the query after opening it (default true)."),
                "activate": Schemas.activate,
            ], required: ["connection", "database", "collection"]),
        outputSchema: Schemas.output(
            Schemas.tabOutput.merging([
                "executed": .boolean(), "count": JSONSchema(types: [.integer, .string, .null]),
                "duration_ms": JSONSchema(types: [.integer, .null]), "plan": JSONSchema(types: [.string, .null]),
                "data_returned": .boolean(),
            ]) { $1 }),
        annotations: ToolAnnotations(
            readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false))

    static let showQuery: BisonTool.Body = { (invocation) throws(ToolFailure) in
        let connection = try await invocation.connection()
        let namespace = try invocation.arguments.namespace()
        invocation.annotate(connection: connection.id, namespace: namespace)
        let query = try QueryArguments.appQuery(invocation.arguments, caps: invocation.settings.caps)
        // Policy already refuses write stages; checked again here since Bison runs this pipeline itself.
        if case .pipeline(let pipeline) = query {
            try QueryArguments.rejectWriteStages(pipeline, database: namespace.database)
        }
        let execute = invocation.arguments.bool("execute", default: true)
        let activate = activation(invocation)
        let outcome = try await perform(invocation, connection) { app throws(AppControlError) in
            try await app.showQuery(
                connection.id, namespace: namespace, query: query, execute: execute, activate: activate)
        }
        var object = tabObject(outcome.tab)
        object["executed"] = .bool(outcome.executed)
        object["count"] = outcome.count.map { ResultShaper.count($0, level: connection.effectiveLevel) } ?? .null
        object["duration_ms"] = outcome.duration.map { .int(milliseconds($0)) } ?? .null
        object["plan"] = outcome.planSummary.map(JSONValue.string) ?? .null
        object["data_returned"] = false
        return .structured(.object(object))
    }

    // MARK: - show_document

    static let showDocumentDefinition = ToolDefinition(
        name: "show_document", title: "Show document in Tallhorn",
        description:
            "Opens one document (by _id, in Extended JSON such as {\"$oid\": \"…\"}) in Tallhorn's document editor, "
            + "read-only until the user unlocks it. Returns the tab id and whether it was found.",
        inputSchema: .object(
            [
                "connection": Schemas.connection, "database": Schemas.database, "collection": Schemas.collection,
                "id": .any(description: "The document's _id as Extended JSON."), "activate": Schemas.activate,
            ], required: ["connection", "database", "collection", "id"]),
        outputSchema: Schemas.output(Schemas.tabOutput.merging(["found": .boolean()]) { $1 }),
        annotations: navigation)

    static let showDocument: BisonTool.Body = { (invocation) throws(ToolFailure) in
        let connection = try await invocation.connection()
        let namespace = try invocation.arguments.namespace()
        invocation.annotate(connection: connection.id, namespace: namespace)
        let id = try invocation.arguments.value("id")
        // `{"$gte": …}` would make `found` a range oracle over `_id` outside the query limits (MCP-35).
        if hasOperator(id) { throw invalid("`id` must be a document's exact _id, not a query operator.") }
        let activate = activation(invocation)
        let outcome = try await perform(invocation, connection) { app throws(AppControlError) in
            try await app.showDocument(connection.id, namespace: namespace, id: id, activate: activate)
        }
        var object = tabObject(outcome.tab)
        object["found"] = .bool(outcome.found)
        return .structured(.object(object))
    }

    // MARK: - show_explain

    static let showExplainDefinition = ToolDefinition(
        name: "show_explain", title: "Show explain plan in Tallhorn",
        description:
            "Opens Tallhorn's Explain view for a find query or a pipeline and returns the tab id with a one-line "
            + "plan summary. Pass exactly one of `find` or `pipeline`.",
        inputSchema: .object(
            [
                "connection": Schemas.connection, "database": Schemas.database, "collection": Schemas.collection,
                "find": Schemas.findSpec, "pipeline": Schemas.pipeline, "activate": Schemas.activate,
            ], required: ["connection", "database", "collection"]),
        outputSchema: Schemas.output(
            Schemas.tabOutput.merging(["summary": JSONSchema(types: [.string, .null])]) { $1 }),
        annotations: navigation)

    static let showExplain: BisonTool.Body = { (invocation) throws(ToolFailure) in
        let connection = try await invocation.connection()
        let namespace = try invocation.arguments.namespace()
        invocation.annotate(connection: connection.id, namespace: namespace)
        let query = try QueryArguments.appQuery(invocation.arguments, caps: invocation.settings.caps)
        let activate = activation(invocation)
        let outcome = try await perform(invocation, connection) { app throws(AppControlError) in
            try await app.showExplain(connection.id, namespace: namespace, query: query, activate: activate)
        }
        var object = tabObject(outcome.tab)
        object["summary"] = outcome.summary.map(JSONValue.string) ?? .null
        return .structured(.object(object))
    }

    // MARK: - open_pipeline_in_builder

    static let openPipelineDefinition = ToolDefinition(
        name: "open_pipeline_in_builder", title: "Open pipeline in Tallhorn",
        description:
            "Opens Tallhorn's Aggregation tab with the pipeline's stages filled in; Tallhorn previews each stage for "
            + "the user. $out and $merge are rejected. Returns the tab id and stage count.",
        inputSchema: .object(
            [
                "connection": Schemas.connection, "database": Schemas.database, "collection": Schemas.collection,
                "pipeline": Schemas.pipeline, "activate": Schemas.activate,
            ], required: ["connection", "database", "collection", "pipeline"]),
        outputSchema: Schemas.output(Schemas.tabOutput.merging(["stage_count": .integer()]) { $1 }),
        annotations: navigation)

    static let openPipelineInBuilder: BisonTool.Body = { (invocation) throws(ToolFailure) in
        let connection = try await invocation.connection()
        let namespace = try invocation.arguments.namespace()
        invocation.annotate(connection: connection.id, namespace: namespace)
        let pipeline = try invocation.arguments.pipeline("pipeline") ?? []
        try QueryArguments.rejectWriteStages(pipeline, database: namespace.database)
        let activate = activation(invocation)
        let tab = try await perform(invocation, connection) { app throws(AppControlError) in
            try await app.openPipelineInBuilder(
                connection.id, namespace: namespace, pipeline: pipeline, activate: activate)
        }
        var object = tabObject(tab)
        object["stage_count"] = .int(Int64(pipeline.count))
        return .structured(.object(object))
    }

    // MARK: - list_open_tabs

    static let listOpenTabsDefinition = ToolDefinition(
        name: "list_open_tabs", title: "List open tabs",
        description:
            "Lists Tallhorn's open tabs on connections shared with agents: id, window, connection, namespace, kind, "
            + "title and whether it's the active tab. Use the id with focus_tab or close_tab.",
        inputSchema: .object(),
        outputSchema: Schemas.output(["tabs": .array(of: .object([:], additionalProperties: true))]),
        annotations: .readOnly)

    static let listOpenTabs: BisonTool.Body = { (invocation) throws(ToolFailure) in
        // Ids come from the app's connections, and nothing stops two from sharing one: keep the first, never trap.
        let visible = Dictionary(
            await invocation.directory.connections().filter(\.isVisible).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first })
        // Tabs on connections agents can't see, or in databases they may not use (MCP-02), aren't listed.
        let tabs = await invocation.environment.app.openTabs().filter { tab in
            guard let connection = visible[tab.connectionID] else { return false }
            return tab.namespace.map { connection.allows(database: $0.database) } ?? true
        }
        invocation.annotate(count: tabs.count)
        let entries: [JSONValue] = tabs.map { tab in
            [
                "id": .string(tab.id), "window": .string(tab.windowID), "connection": .string(tab.connectionID),
                "ns": tab.namespace.map { .string($0.description) } ?? .null, "kind": .string(tab.kind),
                "title": .string(tab.title), "active": .bool(tab.isActive),
            ]
        }
        return ResultShaper.wrappedStructured(["tabs": .array(entries)])
    }

    // MARK: - focus_tab / close_tab

    static let focusTabDefinition = ToolDefinition(
        name: "focus_tab", title: "Focus tab",
        description: "Brings one of Tallhorn's tabs (from list_open_tabs or another tool's tab_id) to the front.",
        inputSchema: .object(["tab_id": .string(description: "Tab id.", minLength: 1)], required: ["tab_id"]),
        outputSchema: Schemas.output(["ok": .boolean()]),
        annotations: navigation)

    static let focusTab: BisonTool.Body = { (invocation) throws(ToolFailure) in
        let (tab, connection) = try await visibleTab(invocation)
        try await perform(invocation, connection) { app throws(AppControlError) in
            try await app.focusTab(tab.id)
        }
        return .structured(["ok": true])
    }

    static let closeTabDefinition = ToolDefinition(
        name: "close_tab", title: "Close tab",
        description:
            "Closes one of Tallhorn's tabs. If it has unsaved edits Tallhorn asks the user, and a refusal returns "
            + "user_rejected.",
        inputSchema: .object(["tab_id": .string(description: "Tab id.", minLength: 1)], required: ["tab_id"]),
        outputSchema: Schemas.output(["ok": .boolean()]),
        annotations: ToolAnnotations(
            readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false))

    static let closeTab: BisonTool.Body = { (invocation) throws(ToolFailure) in
        let (tab, connection) = try await visibleTab(invocation)
        // The policy asks the user before closing a tab with unsaved work; only that approval lets it go.
        let approved = invocation.context.annotations[PolicyVerdictKey.self] == .confirmed
        try await perform(invocation, connection) { app throws(AppControlError) in
            try await app.closeTab(tab.id, discardingUnsavedChanges: approved)
        }
        return .structured(["ok": true])
    }

    // MARK: - get_current_selection

    static let currentSelectionDefinition = ToolDefinition(
        name: "get_current_selection", title: "Get current selection",
        description:
            "Returns what the user is looking at in Tallhorn: the connection, namespace, query text and selected "
            + "_ids. Selected documents are included only at the read level and above when the user turned on "
            + "“Share selected documents”. `selection` is null when nothing shareable is selected.",
        inputSchema: .object(),
        outputSchema: Schemas.output(["selection": JSONSchema(types: [.object, .null])]),
        annotations: .readOnly, meta: ToolDefinition.dataMeta)

    static let currentSelection: BisonTool.Body = { (invocation) throws(ToolFailure) in
        // A selection in a database agents may not use (MCP-02) is reported like one on a hidden connection.
        guard let selection = await invocation.environment.app.currentSelection(),
            let connection = await invocation.directory.connection(selection.connectionID), connection.isVisible,
            selection.namespace.map({ connection.allows(database: $0.database) }) ?? true,
            // What the user selected in `system.*` or an internal database isn't an agent's either (MCP-36).
            selection.namespace.map({
                !RedactionGuard.isSystemCollection($0.collection) && !RedactionGuard.isInternalDatabase($0.database)
            }) ?? true
        else {
            return .structured(["selection": .null])
        }
        invocation.annotate(connection: connection.id, namespace: selection.namespace)
        let redactor = invocation.redactor(for: connection)
        var object: [String: JSONValue] = [
            "connection": .string(connection.id),
            "ns": selection.namespace.map { .string($0.description) } ?? .null,
            "query": selection.queryText.map { .string(redactor.scrub($0)) } ?? .null,
            "selected_ids": .array(selection.selectedIDs.map { ResultShaper.json(redactor.redact($0)) }),
        ]
        var count = selection.selectedIDs.count
        if connection.effectiveLevel >= .read, invocation.settings.shareSelectedDocuments {
            let shaped = ResultShaper.shape(selection.documents, redactor: redactor, caps: invocation.settings.caps)
            object["documents"] = .array(shaped.json)
            object["documents_truncated"] = .bool(shaped.consumed < selection.documents.count)
            count = shaped.json.count
        }
        invocation.annotate(count: count)
        return ResultShaper.wrappedStructured(["selection": .object(object)])
    }

    // MARK: - Helpers

    /// `activate`, defaulting to the user's setting, then throttled (MCP-38).
    static func activation(_ invocation: ToolInvocation) -> Bool {
        let requested = invocation.arguments.raw["activate"]?.boolValue ?? invocation.settings.bringToFront
        return invocation.environment.activation.permit(requested)
    }

    static func tabObject(_ tab: TabHandle) -> [String: JSONValue] {
        [
            "tab_id": .string(tab.tabID), "window_id": .string(tab.windowID), "activated": .bool(tab.activated),
            "link": .string(tabLink(tab.tabID)),
        ]
    }

    static func tabLink(_ id: String) -> String {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) ?? id
        return "\(BisonMCP.urlScheme)://tab/\(encoded)"
    }

    static func link(query: [String: String], path: String) -> String {
        var components = URLComponents()
        components.scheme = BisonMCP.urlScheme
        components.host = path
        components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        return components.string ?? "\(BisonMCP.urlScheme)://\(path)"
    }

    static func milliseconds(_ duration: Duration) -> Int64 {
        let (seconds, attoseconds) = duration.components
        return seconds * 1000 + attoseconds / 1_000_000_000_000_000
    }

    /// The tab named by `tab_id`, if it belongs to a connection agents may see.
    static func visibleTab(_ invocation: ToolInvocation) async throws(ToolFailure) -> (AppTab, AgentConnection) {
        let id = try invocation.arguments.string("tab_id")
        guard let tab = await invocation.environment.app.openTabs().first(where: { $0.id == id }),
            let connection = await invocation.directory.connection(tab.connectionID), connection.isVisible
        else {
            throw ToolFailure(.notFound, "No open tab with id “\(id)”. Call list_open_tabs to see the open tabs.")
        }
        invocation.annotate(connection: connection.id, namespace: tab.namespace)
        return (tab, connection)
    }

    /// Calls the app, mapping its errors to tool errors with scrubbed text.
    @discardableResult
    static func perform<T: Sendable>(
        _ invocation: ToolInvocation, _ connection: AgentConnection,
        _ body: (any AppController) async throws(AppControlError) -> T
    ) async throws(ToolFailure) -> T {
        do {
            return try await body(invocation.environment.app)
        } catch {
            let redactor = invocation.redactor(for: connection)
            func scrub(_ text: String) -> String {
                ErrorScrubber.scrub(text, hosts: connection.hosts, redactor: redactor)
            }
            switch error {
            case .unavailable(let message): throw ToolFailure(.appUnavailable, scrub(message))
            case .notFound(let message): throw ToolFailure(.notFound, scrub(message))
            case .rejectedByUser(let message): throw ToolFailure(.userRejected, scrub(message))
            case .failed(let message): throw ToolFailure(.queryFailed, scrub(message))
            }
        }
    }
}

/// Whether an Extended JSON value has a `$`-operator key at any depth. `$oid`, `$date` and the other Extended JSON
/// type wrappers decode to plain BSON values first, so only real operators remain here.
func hasOperator(_ value: BSONValue) -> Bool {
    switch value {
    case .document(let document), .array(let document):
        document.contains { $0.key.hasPrefix("$") || hasOperator($0.value) }
    default:
        false
    }
}
