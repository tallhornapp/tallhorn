import BisonDomain
import Foundation
import MCPCore
import MCPWire

/// A Bison tool: its published definition, its policy facts and its body.
struct BisonTool: MCPTool {
    typealias Body = @Sendable (ToolInvocation) async throws(ToolFailure) -> ToolResult

    let definition: ToolDefinition
    let spec: ToolSpec
    let environment: ToolEnvironment
    let body: Body

    func call(_ arguments: [String: JSONValue], context: ToolContext) async throws(ToolFailure) -> ToolResult {
        let settings = await environment.directory.settings()
        let invocation = ToolInvocation(
            arguments: ToolArguments(arguments), context: context, environment: environment, settings: settings)
        // Everything the call sets off in the app, even indirectly (a dashboard's widgets it opened), connects as the
        // agent: never asking the user about an SSH server's key (CONN-16). The policy's lookups before it do too.
        return try await ConnectInitiator.run(as: .agent) { () async throws(ToolFailure) in
            try await body(invocation)
        }
    }
}

/// The tool set: the same list for every client (MCP rules), sorted by the registry.
enum BisonTools {
    /// Policy facts by tool name, for `BisonPolicyEngine`.
    static let specs: [String: ToolSpec] = [
        "list_connections": ToolSpec(kind: .global, minimumLevel: nil),
        "list_databases": ToolSpec(kind: .metadata, minimumLevel: .showInApp),
        "list_collections": ToolSpec(kind: .metadata, minimumLevel: .showInApp),
        "get_schema": ToolSpec(kind: .metadata, minimumLevel: .showInApp),
        "list_indexes": ToolSpec(kind: .metadata, minimumLevel: .showInApp),
        "count": ToolSpec(kind: .metadata, minimumLevel: .showInApp),
        "explain": ToolSpec(kind: .metadata, minimumLevel: .showInApp),
        "find": ToolSpec(kind: .readData, minimumLevel: .read),
        "aggregate": ToolSpec(kind: .readData, minimumLevel: .read),
        "distinct": ToolSpec(kind: .readData, minimumLevel: .read),
        "get_more": ToolSpec(kind: .readData, minimumLevel: .read),
        "insert_documents": ToolSpec(kind: .write, minimumLevel: .readWrite),
        "update_documents": ToolSpec(kind: .write, minimumLevel: .readWrite),
        "delete_documents": ToolSpec(kind: .write, minimumLevel: .readWrite),
        "open_connection": ToolSpec(kind: .appControl, minimumLevel: .showInApp),
        "open_collection": ToolSpec(kind: .appControl, minimumLevel: .showInApp),
        "show_query": ToolSpec(kind: .appControl, minimumLevel: .showInApp),
        "show_document": ToolSpec(kind: .appControl, minimumLevel: .showInApp),
        "show_explain": ToolSpec(kind: .appControl, minimumLevel: .showInApp),
        "open_pipeline_in_builder": ToolSpec(kind: .appControl, minimumLevel: .showInApp),
        "list_open_tabs": ToolSpec(kind: .global, minimumLevel: nil),
        "focus_tab": ToolSpec(kind: .global, minimumLevel: nil),
        "close_tab": ToolSpec(kind: .global, minimumLevel: nil),
        "get_current_selection": ToolSpec(kind: .global, minimumLevel: nil),
        "list_saved_queries": ToolSpec(kind: .global, minimumLevel: nil),
        "save_query": ToolSpec(kind: .appControl, minimumLevel: .showInApp),
        "run_saved_query": ToolSpec(kind: .readData, minimumLevel: .read),
        "open_query_in_builder": ToolSpec(kind: .appControl, minimumLevel: .showInApp),
        // Dashboards span connections; `BisonPolicyEngine` checks every connection a call touches.
        "list_dashboards": ToolSpec(kind: .global, minimumLevel: nil),
        "open_dashboard": ToolSpec(kind: .global, minimumLevel: nil),
        "save_dashboard": ToolSpec(kind: .global, minimumLevel: nil),
        "save_dashboard_widget": ToolSpec(kind: .global, minimumLevel: nil),
        "remove_dashboard_widget": ToolSpec(kind: .global, minimumLevel: nil),
        "delete_dashboard": ToolSpec(kind: .global, minimumLevel: nil),
    ]

    static func all(environment: ToolEnvironment) -> [any MCPTool] {
        (DataTools.all + AppControlTools.all + QueryTools.all + DashboardTools.all).map { definition, body in
            BisonTool(
                definition: definition, spec: specs[definition.name] ?? ToolSpec(kind: .global, minimumLevel: nil),
                environment: environment, body: body)
        }
    }
}

/// Schema building blocks shared by the tool definitions.
enum Schemas {
    static let connection = JSONSchema.string(
        description: "Connection id from list_connections. Required on every call.", minLength: 1)
    static let database = JSONSchema.string(description: "Database name.", minLength: 1)
    static let collection = JSONSchema.string(description: "Collection name.", minLength: 1)
    static let activate = JSONSchema.boolean(
        description: "Bring Tallhorn to the front. Defaults to the user's setting (usually true).")

    /// A document argument: a JSON object, or an Extended JSON string when key order or exact types matter.
    static func document(_ description: String) -> JSONSchema {
        JSONSchema(types: [.object, .string], description: description)
    }

    static let filter = document(
        "MongoDB query filter in Extended JSON, e.g. {\"status\": \"failed\", \"createdAt\": {\"$gte\": "
            + "{\"$date\": \"2026-09-01T00:00:00Z\"}}}. Omit or {} for all documents.")
    static let projection = document("Projection, e.g. {\"name\": 1, \"_id\": 0}.")
    static let sort = JSONSchema(
        types: [.object, .array, .string],
        description:
            "Sort. One key as an object ({\"createdAt\": -1}); several keys as an array of one-key objects "
            + "([{\"status\": 1}, {\"createdAt\": -1}]) because JSON objects are unordered.")
    static let pipeline = JSONSchema(
        types: [.array, .string],
        description:
            "Aggregation pipeline: an array of stage objects, or one Extended JSON string holding the array "
            + "(use the string form when a $sort has several keys).",
        items: JSONSchema(types: [.object, .string]))

    static func limit(_ caps: ResultCaps = ResultCaps()) -> JSONSchema {
        .integer(
            description: "Maximum documents to return (default \(caps.defaultDocuments), at most "
                + "\(ResultCaps.hardMaximumDocuments)).",
            minimum: 1, maximum: Int64(ResultCaps.hardMaximumDocuments))
    }

    static let skip = JSONSchema.integer(description: "Documents to skip.", minimum: 0)

    /// `find: {filter, projection, sort, limit}` for app-control and explain tools.
    static let findSpec = JSONSchema.object(
        ["filter": filter, "projection": projection, "sort": sort, "limit": limit()],
        description: "A find query.")

    /// An object inside a result: the members it has, and room for more. `.object` rejects undeclared keys (right for
    /// arguments), and a client that checks results against the schema (Claude Code) drops a whole result for one, as
    /// list_dashboards, list_saved_queries and run_saved_query did.
    static func record(_ properties: [String: JSONSchema] = [:]) -> JSONSchema {
        .object(properties, additionalProperties: true)
    }

    /// A string, or null when there's none.
    static let optionalString = JSONSchema(types: [.string, .null])

    /// An output schema that also admits the error form `{error: {code, message}}`.
    static func output(_ properties: [String: JSONSchema]) -> JSONSchema {
        var all = properties
        all["error"] = .object(
            ["code": .string(), "message": .string()], additionalProperties: false,
            description: "Present only on errors.")
        return .object(all, additionalProperties: true)
    }

    static let namespaceOutput: [String: JSONSchema] = [
        "connection": .string(), "database": .string(), "collection": .string(),
    ]

    static let count = JSONSchema(
        types: [.integer, .string], description: "Exact count at read level and above; a bucket like \"10–99\" below.")

    static let tabOutput: [String: JSONSchema] = [
        "tab_id": .string(), "window_id": .string(), "activated": .boolean(),
        "link": .string(description: "tallhorn://tab/<id>; open it if Tallhorn didn't come to the front."),
    ]
}

extension ToolDefinition {
    /// Data tools return large results inline in Claude Code.
    static let dataMeta: [String: JSONValue] = ["anthropic/maxResultSizeChars": .int(BisonMCP.maxResultSizeChars)]
}
