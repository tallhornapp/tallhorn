import BSONCore
import BisonDomain
import Foundation
import MCPCore
import MCPPolicy
import MCPWire

/// Saved queries and the Query Builder for agents (QRY-05, QRY-09): list, save, run, and open for the user.
/// Every call goes through `BisonPolicyEngine` like the other tools: the query text becomes the same database
/// operation `find`/`aggregate` would run, so levels, forbidden operators and redaction apply unchanged.
enum QueryTools {
    static var all: [(ToolDefinition, BisonTool.Body)] {
        [
            (listDefinition, list),
            (saveDefinition, save),
            (runDefinition, run),
            (openDefinition, open),
        ]
    }

    static let queryText = JSONSchema.string(
        description:
            "The query as the user would type it in Tallhorn's Query Builder: mongosh such as "
            + "db.orders.find({ status: \"paid\" }).sort({ createdAt: -1 }).limit(20), db.orders.aggregate([…]), "
            + "db.orders.countDocuments({…}) or db.orders.distinct(\"field\", {…}); or a bare filter { … } / pipeline "
            + "[ … ] for `collection`. Read-only: writes, $out and $merge are refused.",
        minLength: 1)

    // MARK: - list_saved_queries

    static let listDefinition = ToolDefinition(
        name: "list_saved_queries", title: "List saved queries",
        description:
            "Lists the user's saved queries (Query Builder): global ones, and collection ones for connections you "
            + "can see. Filter by connection, database, collection or search text. Returns ids for run_saved_query "
            + "and open_query_in_builder.",
        inputSchema: .object([
            "connection": JSONSchema.string(description: "Only queries for this connection (plus global ones)."),
            "database": JSONSchema.string(description: "Only collection queries in this database."),
            "collection": JSONSchema.string(description: "Only collection queries on this collection."),
            "search": JSONSchema.string(description: "Words to match in the name, folder or text."),
        ]),
        outputSchema: Schemas.output([
            "queries": .array(
                of: Schemas.record([
                    "id": .string(), "name": .string(), "folder": Schemas.optionalString,
                    "kind": .string(enum: ["query", "script"]),
                    "text": JSONSchema(types: [.string, .null], description: "Null for scripts."),
                    "scope": .string(enum: ["global", "collection"]),
                    "connection": .string(), "database": .string(), "collection": .string(),
                ]))
        ]),
        annotations: ToolAnnotations(
            readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false))

    static let list: BisonTool.Body = { (invocation) throws(ToolFailure) in
        guard let store = invocation.environment.savedQueries else { throw unavailable }
        // Global queries are listed alongside the connections agents can see; with none visible there's nothing.
        guard await invocation.directory.connections().contains(where: \.isVisible) else {
            invocation.annotate(count: 0)
            return .structured(["queries": []])
        }
        let queries: [SavedQuery]
        do {
            queries = try await store.all()
        } catch {
            throw ToolFailure(.internalError, "Tallhorn couldn't read the saved queries.")
        }
        let wanted = invocation.arguments.raw["connection"]?.stringValue
        let database = invocation.arguments.raw["database"]?.stringValue
        let collection = invocation.arguments.raw["collection"]?.stringValue
        let search = invocation.arguments.raw["search"]?.stringValue ?? ""
        let settings = invocation.settings
        let global = Redactor(patterns: Redactor.commonSecretPatterns + settings.redactionPatterns)
        var listed: [JSONValue] = []
        for query in queries where query.matches(search) {
            switch query.scope {
            case .global:
                listed.append(object(query, redactor: global))
            case .collection(let id, let namespace):
                guard wanted == nil || wanted == id.uuidString,
                    database == nil || database == namespace.database,
                    collection == nil || collection == namespace.collection,
                    let connection = await invocation.directory.connection(id.uuidString), connection.isVisible,
                    connection.allows(database: namespace.database)
                else { continue }
                listed.append(object(query, redactor: settings.redactor(for: connection)))
            }
        }
        invocation.annotate(count: listed.count)
        // Names, folders and text are the user's (or a teammate's) words: untrusted, like documents (MCP-33).
        return ResultShaper.wrappedStructured(["queries": .array(listed)])
    }

    /// Text scrubbed like the current selection's query: values of redacted fields never leave Bison. Scripts
    /// (QRY-10) are listed without their text: agents can't run them, and a script can hold anything (literal
    /// data, credentials for other systems) that redaction can't recognize.
    static func object(_ query: SavedQuery, redactor: Redactor) -> JSONValue {
        let isStatement = (try? QueryStatementParser.parse(query.text)) != nil
        var object: [String: JSONValue] = [
            "id": .string(query.id.uuidString), "name": .string(query.name),
            "folder": query.folder.map(JSONValue.string) ?? .null,
            "kind": .string(isStatement ? "query" : "script"),
            "text": isStatement ? .string(redactor.scrub(query.text)) : .null,
        ]
        switch query.scope {
        case .global:
            object["scope"] = "global"
        case .collection(let id, let namespace):
            object["scope"] = "collection"
            object["connection"] = .string(id.uuidString)
            object["database"] = .string(namespace.database)
            object["collection"] = .string(namespace.collection)
        }
        return .object(object)
    }

    // MARK: - save_query

    static let saveDefinition = ToolDefinition(
        name: "save_query", title: "Save a query",
        description:
            "Saves a read-only query in the user's Query Builder (show_in_app level). By default it belongs to "
            + "`collection` on `connection`; `global: true` makes it available on any collection. Only the text is "
            + "saved; nothing runs.",
        inputSchema: .object(
            [
                "connection": Schemas.connection, "database": Schemas.database,
                "collection": JSONSchema.string(
                    description: "Collection it belongs to (optional when the text names one, e.g. db.orders.find())."),
                "name": JSONSchema.string(description: "Name shown in the user's list.", minLength: 1),
                "folder": JSONSchema.string(description: "Optional folder."),
                "text": queryText,
                "global": .boolean(description: "Save it for any collection instead of this one (default false)."),
            ], required: ["connection", "database", "name", "text"]),
        outputSchema: Schemas.output(["id": .string(), "name": .string(), "scope": .string()]),
        annotations: ToolAnnotations(
            readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false))

    static let save: BisonTool.Body = { (invocation) throws(ToolFailure) in
        guard let store = invocation.environment.savedQueries else { throw unavailable }
        let connection = try await invocation.connection()
        let database = try invocation.arguments.string("database")
        let text = try invocation.arguments.string("text")
        let name = try invocation.arguments.string("name").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 200 else { throw invalid("`name` must be 1–200 characters.") }
        let statement = try parse(text)
        let folder = invocation.arguments.raw["folder"]?.stringValue?.trimmingCharacters(in: .whitespaces)
        let scope: SavedQuery.Scope
        if invocation.arguments.bool("global", default: false) {
            scope = .global
        } else {
            guard let collection = statement.collection ?? invocation.arguments.raw["collection"]?.stringValue,
                let id = UUID(uuidString: connection.id)
            else {
                throw invalid("Name the collection: pass `collection`, write db.<collection>.find(…), or set global.")
            }
            let namespace = MongoNamespace(database: database, collection: collection)
            invocation.annotate(connection: connection.id, namespace: namespace)
            scope = .collection(connectionID: id, namespace: namespace)
        }
        let query = SavedQuery(
            name: name, folder: folder?.isEmpty == false ? folder : nil, scope: scope, text: text)
        do {
            try await store.save(query)
        } catch {
            throw ToolFailure(.internalError, "Tallhorn couldn't save the query.")
        }
        invocation.annotate(count: 1)
        return .structured([
            "id": .string(query.id.uuidString), "name": .string(query.name),
            "scope": query.scope == .global ? "global" : "collection",
        ])
    }

    // MARK: - run_saved_query

    static let runDefinition = ToolDefinition(
        name: "run_saved_query", title: "Run a saved query",
        description:
            "Runs a saved query and returns its results (read level), redacted, capped and wrapped as untrusted data "
            + "like find and aggregate. A collection query runs on its own collection (pass its `connection`); a "
            + "global one needs `database` and, unless its text names one, `collection`.",
        inputSchema: .object(
            [
                "connection": Schemas.connection, "id": JSONSchema.string(description: "From list_saved_queries."),
                "database": JSONSchema.string(description: "For global queries."),
                "collection": JSONSchema.string(description: "For global queries without a collection in the text."),
                "limit": Schemas.limit(),
            ], required: ["connection", "id"]),
        outputSchema: Schemas.output(
            Schemas.namespaceOutput.merging([
                "documents": .array(of: Schemas.record()), "values": .array(of: .any()), "count": .any(),
                "returned": .integer(), "truncated": .boolean(), "next_cursor": .any(),
            ]) { $1 }),
        annotations: .readOnly, meta: ToolDefinition.dataMeta)

    static let run: BisonTool.Body = { (invocation) throws(ToolFailure) in
        let connection = try await invocation.connection()
        let (query, namespace) = try await savedQuery(invocation, connection: connection)
        invocation.annotate(connection: connection.id, namespace: namespace)
        guard let statement = try? QueryStatementParser.parse(query.text) else { throw savedScript }
        guard !statement.writesData else {
            throw invalid("This saved pipeline writes ($out or $merge); agents can't run it.")
        }
        let caps = invocation.settings.caps
        let limit = QueryArguments.limit(invocation.arguments, caps: caps)
        switch statement {
        case .find(_, let parts):
            let query = FindQuery(
                filter: parts.filter, projection: parts.projection, sort: parts.sort, collation: parts.collation,
                skip: parts.skip, limit: min(parts.limit ?? limit, limit), maxTimeMS: caps.maxTimeMS)
            return try await DocumentPaging.find(
                query, namespace: namespace, connection: connection, invocation: invocation)
        case .aggregate(_, let pipeline):
            return try await DocumentPaging.aggregate(
                pipeline, offset: 0, limit: limit, namespace: namespace, connection: connection, invocation: invocation)
        case .count(_, let filter):
            let client = try await invocation.client(for: connection)
            let count = try await invocation.run(on: connection) {
                try await client.count(filter, in: namespace, maxTimeMS: caps.maxTimeMS)
            }
            invocation.annotate(count: 1)
            return .structured(
                DataTools.namespaceObject(connection, namespace, ["count": .int(count), "returned": .int(1)]))
        case .distinct(_, let field, let filter):
            return try await DataTools.distinctResult(
                field: field, filter: filter, namespace: namespace, connection: connection, invocation: invocation)
        }
    }

    // MARK: - open_query_in_builder

    static let openDefinition = ToolDefinition(
        name: "open_query_in_builder", title: "Open a query in the Query Builder",
        description:
            "Shows a query in Tallhorn's Query Builder for the user (show_in_app level): `text`, or the saved query `id`. "
            + "With `run: true` Tallhorn runs it and shows the results to the user; you get only the count and time. "
            + "On production connections running asks the user once per session.",
        inputSchema: .object(
            [
                "connection": Schemas.connection, "database": Schemas.database,
                "collection": JSONSchema.string(description: "Collection for a bare filter or pipeline."),
                "text": queryText, "id": JSONSchema.string(description: "A saved query id (instead of `text`)."),
                "run": .boolean(description: "Run it in Tallhorn (default false)."), "activate": Schemas.activate,
            ], required: ["connection", "database"]),
        outputSchema: Schemas.output([
            "executed": .boolean(), "count": .any(), "duration_ms": .any(), "activated": .boolean(),
            "data_returned": .boolean(),
        ]),
        annotations: ToolAnnotations(
            readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false))

    static let open: BisonTool.Body = { (invocation) throws(ToolFailure) in
        let connection = try await invocation.connection()
        let (text, savedID, savedNamespace) = try await queryText(invocation)
        // A collection's saved query runs on its own collection, the one the policy checked: `database` and
        // `collection` can't point it anywhere else (at `system.users`, say).
        let database: String
        if let savedNamespace {
            database = savedNamespace.database
        } else {
            database = try invocation.arguments.string("database")
        }
        let collection = savedNamespace?.collection ?? invocation.arguments.raw["collection"]?.stringValue
        if savedID != nil, (try? QueryStatementParser.parse(text)) == nil { throw savedScript }
        let statement = try parse(text)
        let namespace = (statement.collection ?? collection).map { MongoNamespace(database: database, collection: $0) }
        invocation.annotate(connection: connection.id, namespace: namespace)
        let run = invocation.arguments.bool("run", default: false)
        guard !(run && statement.writesData) else {
            throw invalid("This pipeline writes ($out or $merge); agents can't run it.")
        }
        let activate = AppControlTools.activation(invocation)
        let outcome = try await AppControlTools.perform(invocation, connection) { app throws(AppControlError) in
            try await app.openQueryBuilder(
                connection.id, database: database, collection: collection, text: text, savedQueryID: savedID, run: run,
                activate: activate)
        }
        return .structured([
            "executed": .bool(outcome.executed),
            "count": outcome.count.map { ResultShaper.count($0, level: connection.effectiveLevel) } ?? .null,
            "duration_ms": outcome.duration.map { .int(AppControlTools.milliseconds($0)) } ?? .null,
            "activated": .bool(outcome.activated), "data_returned": false,
        ])
    }

    // MARK: - Helpers

    static let unavailable = ToolFailure(.appUnavailable, "Saved queries aren't available in this session.")
    /// Never echoes the script's parse error: that could quote the script.
    static let savedScript = invalid("That saved query is a script; agents can open and run single queries only.")

    static func parse(_ text: String) throws(ToolFailure) -> QueryStatement {
        do throws(QueryStatementError) {
            return try QueryStatementParser.parse(text)
        } catch {
            if looksLikeScript(text) { throw scriptRefused }
            throw invalid("The query isn't valid: \(agentMessage(error, in: text))")
        }
    }

    static let scriptRefused = invalid(
        "This is a script. Agents can run single queries only: one db.<collection>.find(…), aggregate(…), "
            + "countDocuments(…) or distinct(…), or a bare filter { … } or pipeline [ … ]. The user can run scripts in "
            + "the Query Builder.")

    /// The parser's error in English. Its messages are written for the Query Builder in the user's language, and
    /// text for agents stays English (`AgentFacingText`), so in another language the agent gets where the problem is
    /// instead.
    static func agentMessage(
        _ error: QueryStatementError, in text: String, englishUI: Bool = AgentFacingText.isEnglishUI
    ) -> String {
        let before = Array(text.utf16.prefix(max(0, error.offset)))
        let lineStart = before.lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
        let line = before.count { $0 == 0x0A } + 1
        let column = before.count - lineStart + 1
        return AgentFacingText.choose(
            error.message,
            otherwise: "check the syntax at line \(line), column \(column). Write one db.<collection>.find(…), "
                + "aggregate(…), countDocuments(…) or distinct(…) call, or a bare filter { … } or pipeline [ … ].",
            englishUI: englishUI)
    }

    /// Several statements, or JavaScript around a query (QRY-10 scripts), as opposed to a malformed single query.
    /// Read token by token, so text inside strings never counts, and a word used as an object key (`$cond: { if: … }`,
    /// `$lookup: { let: … }`) is a key, not a keyword.
    static func looksLikeScript(_ text: String) -> Bool {
        let units = Array(text.utf16)
        let tokens = ShellLexer.tokens(in: text).filter { $0.kind != .comment }
        for (index, token) in tokens.enumerated() {
            let word = String(decoding: units[token.range], as: UTF16.self)
            // A `;` with more code after it: two statements.
            if word == ";", index + 1 < tokens.count { return true }
            guard token.kind == .identifier else { continue }
            if scriptWords.contains(String(word.prefix { $0 != "." })) { return true }
        }
        return false
    }

    /// JavaScript keywords and shell helpers that never appear in a single query.
    static let scriptWords: Set<String> = [
        "const", "let", "var", "for", "while", "function", "if", "return", "print", "printjson", "console",
    ]

    /// The saved query `id` and where it runs, checked against the `connection` the policy approved.
    static func savedQuery(_ invocation: ToolInvocation, connection: AgentConnection) async throws(ToolFailure)
        -> (SavedQuery, MongoNamespace)
    {
        guard let store = invocation.environment.savedQueries else { throw unavailable }
        let id = try invocation.arguments.string("id")
        let notFound = ToolFailure(
            .notFound, "No saved query with id “\(id)” for this connection. Call list_saved_queries.")
        guard let uuid = UUID(uuidString: id), let query = try? await store.all().first(where: { $0.id == uuid }) else {
            throw notFound
        }
        switch query.scope {
        case .collection(let owner, let namespace):
            guard owner.uuidString == connection.id else { throw notFound }
            return (query, namespace)
        case .global:
            let database = try invocation.arguments.string("database")
            guard
                let collection = (try? QueryStatementParser.parse(query.text))?.collection
                    ?? invocation.arguments.raw["collection"]?.stringValue
            else { throw invalid("This global query needs `collection`.") }
            return (query, MongoNamespace(database: database, collection: collection))
        }
    }

    /// `text`, or the text of saved query `id` (which must belong to this connection or be global) with the
    /// collection it's saved for.
    static func queryText(_ invocation: ToolInvocation) async throws(ToolFailure) -> (
        text: String, id: UUID?, namespace: MongoNamespace?
    ) {
        if let text = invocation.arguments.raw["text"]?.stringValue, !text.isEmpty { return (text, nil, nil) }
        guard let id = invocation.arguments.raw["id"]?.stringValue else {
            throw invalid("Pass `text` or a saved query `id`.")
        }
        let connection = try await invocation.connection()
        guard let store = invocation.environment.savedQueries, let uuid = UUID(uuidString: id),
            let query = try? await store.all().first(where: { $0.id == uuid }),
            query.scope == .global
                || query.applies(to: UUID(uuidString: connection.id), namespace: namespace(of: query))
        else { throw ToolFailure(.notFound, "No saved query with id “\(id)” for this connection.") }
        return (query.text, query.id, namespace(of: query))
    }

    private static func namespace(of query: SavedQuery) -> MongoNamespace? {
        if case .collection(_, let namespace) = query.scope { return namespace }
        return nil
    }
}
