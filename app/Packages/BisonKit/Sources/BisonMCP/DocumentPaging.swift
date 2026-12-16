import BSONCore
import BisonDomain
import Foundation
import MCPCore
import MCPPolicy
import MCPWire

/// Runs a page of `find` / `aggregate`, shapes it (redaction, budget, untrusted wrapping) and seals
/// a `next_cursor` when there is more (MCP-32, MCP-33, MCP-34).
enum DocumentPaging {
    static let outputProperties: [String: JSONSchema] = Schemas.namespaceOutput.merging([
        "documents": .array(of: .object([:], additionalProperties: true)),
        "returned": .integer(),
        "truncated": .boolean(),
        "next_cursor": JSONSchema(types: [.string, .null], description: "Pass to get_more when truncated."),
    ]) { $1 }

    static func find(
        _ query: FindQuery, namespace: MongoNamespace, connection: AgentConnection, invocation: ToolInvocation
    ) async throws(ToolFailure) -> ToolResult {
        let client = try await invocation.client(for: connection)
        // The byte budget bounds what Bison buffers for huge documents (500 × 16 MB before shaping trims to 1 MB),
        // as it does for pipelines.
        var budgeted = query
        budgeted.maxBytes = invocation.settings.caps.maxBytes
        let page = try await invocation.run(on: connection) { [budgeted] in
            try await client.find(budgeted, in: namespace)
        }
        let documents = Array(page.documents.prefix(query.limit))
        let shaped = ResultShaper.shape(
            documents, redactor: invocation.redactor(for: connection), caps: invocation.settings.caps)
        // Reading stopped at the byte budget: there may be more even when every document read was shaped.
        let hitByteBudget = page.documents.reduce(0) { $0 + $1.byteCount } >= invocation.settings.caps.maxBytes
        let more =
            page.hasMore || page.documents.count > query.limit || shaped.consumed < documents.count || hitByteBudget
        var cursor: String?
        if more {
            cursor = invocation.environment.sealer.seal(
                CursorState(
                    find: query, namespace: namespace, connection: connection.id, offset: query.skip + shaped.consumed,
                    limit: query.limit, principal: CursorSealer.principalHash(invocation.principal.key),
                    expires: invocation.environment.sealer.expiry()))
        }
        return result(shaped, truncated: more, cursor: cursor, namespace: namespace, connection: connection, invocation)
    }

    static func aggregate(
        _ pipeline: [BSONDocument], offset: Int, limit: Int, namespace: MongoNamespace, connection: AgentConnection,
        invocation: ToolInvocation
    ) async throws(ToolFailure) -> ToolResult {
        var paged = pipeline
        if offset > 0 { paged.append(["$skip": .int64(Int64(offset))]) }
        paged.append(["$limit": .int64(Int64(limit + 1))])
        // The byte budget bounds what Bison buffers for a pipeline that builds huge documents (security review).
        let options = AggregateOptions(
            maxTimeMS: invocation.settings.caps.maxTimeMS, limit: limit + 1, maxBytes: invocation.settings.caps.maxBytes
        )
        let client = try await invocation.client(for: connection)
        let results = try await invocation.run(on: connection) {
            try await client.aggregate(paged, in: namespace, options: options)
        }
        let documents = Array(results.prefix(limit))
        let shaped = ResultShaper.shape(
            documents, redactor: invocation.redactor(for: connection), caps: invocation.settings.caps)
        // Reading stopped at the byte budget: there may be more even when every document read was shaped.
        let hitByteBudget = results.reduce(0) { $0 + $1.byteCount } >= invocation.settings.caps.maxBytes
        let more = results.count > limit || shaped.consumed < documents.count || hitByteBudget
        var cursor: String?
        if more {
            cursor = invocation.environment.sealer.seal(
                CursorState(
                    aggregate: pipeline, namespace: namespace, connection: connection.id,
                    offset: offset + shaped.consumed, limit: limit,
                    principal: CursorSealer.principalHash(invocation.principal.key),
                    expires: invocation.environment.sealer.expiry()))
        }
        return result(shaped, truncated: more, cursor: cursor, namespace: namespace, connection: connection, invocation)
    }

    private static func result(
        _ shaped: ShapedDocuments, truncated: Bool, cursor: String?, namespace: MongoNamespace,
        connection: AgentConnection, _ invocation: ToolInvocation
    ) -> ToolResult {
        invocation.annotate(count: shaped.json.count)
        let structured = DataTools.namespaceObject(
            connection, namespace,
            [
                "documents": .array(shaped.json), "returned": .int(Int64(shaped.json.count)),
                "truncated": .bool(truncated), "next_cursor": cursor.map(JSONValue.string) ?? .null,
            ])
        return ResultShaper.dataResult(structured: structured, documentsKey: "documents", documentsText: shaped.text)
    }
}

/// Argument helpers shared by several tools.
enum QueryArguments {
    static func limit(_ arguments: ToolArguments, caps: ResultCaps) -> Int {
        min(max(arguments.int("limit", default: caps.defaultDocuments), 1), caps.maxDocuments)
    }

    /// `find: {…}` or `pipeline: […]`, exactly one.
    static func appQuery(_ arguments: ToolArguments, caps: ResultCaps) throws(ToolFailure) -> AppQuery {
        switch (arguments.has("find"), arguments.has("pipeline")) {
        case (true, false):
            let spec = ToolArguments(arguments.raw["find"]?.objectValue ?? [:])
            return .find(
                FindQuery(
                    filter: try spec.document("filter") ?? [:], projection: try spec.document("projection"),
                    sort: try spec.sort("sort"), limit: limit(spec, caps: caps), maxTimeMS: caps.maxTimeMS))
        case (false, true):
            let stages = try arguments.pipeline("pipeline") ?? []
            return .pipeline(stages)
        default:
            throw invalid("Pass exactly one of `find` or `pipeline`.")
        }
    }

    /// The operation an `AppQuery` amounts to, for the safety checks.
    static func operation(_ query: AppQuery, namespace: MongoNamespace) -> DatabaseOperation {
        switch query {
        case .find(let find): .find(namespace, filter: find.filter, projection: find.projection, sort: find.sort)
        case .pipeline(let stages): .aggregate(namespace, pipeline: stages)
        }
    }

    static func rejectWriteStages(_ pipeline: [BSONDocument], database: String) throws(ToolFailure) {
        guard SafetyValidator.writeStages(in: pipeline, database: database).isEmpty else {
            throw invalid("$out and $merge aren't allowed here; aggregate only reads.")
        }
    }

    static func fieldPath(_ field: String) throws(ToolFailure) -> String {
        guard !field.hasPrefix("$"), !field.contains("\0"),
            !field.split(separator: ".", omittingEmptySubsequences: false).contains(where: \.isEmpty)
        else {
            throw invalid("`field` must be a field path such as status or address.city.")
        }
        return field
    }

    static func documents(_ arguments: ToolArguments) throws(ToolFailure) -> [BSONDocument] {
        let values = arguments.raw["documents"]?.arrayValue ?? []
        guard !values.isEmpty else { throw invalid("`documents` must hold at least one document.") }
        return try values.map { (value) throws(ToolFailure) -> BSONDocument in
            try BSONArguments.document(value, argument: "documents")
        }
    }

    struct UpdateRequest: Sendable {
        var filter: BSONDocument
        var update: BSONDocument
        var multi: Bool
        var upsert: Bool
    }

    static func update(_ arguments: ToolArguments) throws(ToolFailure) -> UpdateRequest {
        let filter = try arguments.document("filter") ?? [:]
        guard let update = try arguments.document("update"), !update.isEmpty else {
            throw invalid("`update` must hold update operators such as {\"$set\": {…}}.")
        }
        guard update.keys.allSatisfy({ $0.hasPrefix("$") }) else {
            throw invalid(
                "`update` must use update operators such as $set or $unset; replacing whole documents isn't allowed.")
        }
        let multi = arguments.bool("multi", default: false)
        let upsert = arguments.bool("upsert", default: false)
        // An upsert can't be pinned to the documents counted at approval (it may insert), so it's single-document.
        if multi && upsert {
            throw invalid("`upsert` works on one document at a time; send `multi: false`, or insert separately.")
        }
        return UpdateRequest(filter: filter, update: update, multi: multi, upsert: upsert)
    }
}
