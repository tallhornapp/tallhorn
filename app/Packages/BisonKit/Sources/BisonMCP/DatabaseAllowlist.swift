import BSONCore
import BisonDomain
import Foundation
import MCPCore

/// MCP-02 in one place: which databases an operation touches, and whether a connection's list allows them all. The
/// policy engine checks every data tool, cursor and dashboard widget with it; tools re-check what they resolved.
enum DatabaseAllowlist {
    /// Why an operation can't run under a connection's list.
    enum Violation: Hashable, Sendable {
        /// A database that isn't on the list.
        case database(String)
        /// A `$lookup`, `$graphLookup`, `$unionWith`, `$out` or `$merge` whose target can't be worked out statically
        /// (it's refused rather than guessed).
        case unresolved(stage: String, path: String)
    }

    /// The first thing `operation` uses that `connection`'s list doesn't allow: its own database, then every
    /// pipeline target at any depth. nil when the connection has no list or allows it all.
    static func violation(_ operation: DatabaseOperation, on connection: AgentConnection) -> Violation? {
        guard connection.allowedDatabases != nil else { return nil }
        if !connection.allows(database: operation.database) { return .database(operation.database) }
        guard case .aggregate(_, let pipeline, _) = operation else { return nil }
        for reference in SafetyValidator.referencedNamespaces(pipeline, database: operation.database) {
            guard let namespace = reference.namespace else {
                return .unresolved(stage: reference.stage, path: reference.path)
            }
            if !connection.allows(database: namespace.database) { return .database(namespace.database) }
        }
        return nil
    }

    /// The refusal, naming what the agent itself sent. A database the agent didn't name (one of the user's, from a
    /// widget or saved query) is never named back: agents don't learn databases outside the list.
    static func message(_ violation: Violation, connection: AgentConnection) -> String {
        switch violation {
        case .database(let database):
            "“\(database)” isn't one of the databases agents may use on “\(connection.name)”. Call list_databases for "
                + "the ones you can use; the user can change the list in the connection's Agents settings."
        case .unresolved(let stage, let path):
            "\(stage) at \(path) names no fixed collection, and agents on “\(connection.name)” may use only some "
                + "databases. Name the target collection directly."
        }
    }

    /// Databases `operation`'s pipeline names itself (`{ db: "x", coll: … }` targets), as opposed to ones it inherits
    /// from the operation's own database.
    static func namedDatabases(in operation: DatabaseOperation) -> Set<String> {
        guard case .aggregate(_, let pipeline, _) = operation else { return [] }
        // Under an empty database name, targets without a `db` resolve to "", which no real database is.
        return Set(SafetyValidator.referencedNamespaces(pipeline, database: "").compactMap(\.namespace?.database))
            .subtracting([""])
    }

    /// What a dashboard widget runs; nil when it can run nothing (a query or build that doesn't compile).
    static func operation(database: String, collection: String?, chart: ChartQuery?, query: String?)
        -> DatabaseOperation?
    {
        if let chart {
            guard let pipeline = try? ChartPipeline.build(chart, limit: DataSource.maxLimit) else { return nil }
            return .aggregate(MongoNamespace(database: database, collection: collection ?? ""), pipeline: pipeline)
        }
        guard let query, let statement = try? QueryStatementParser.parse(query) else { return nil }
        return statement.operation(database: database, collection: collection ?? "")
    }

    /// What a saved widget runs.
    static func operation(of source: DataSource) -> DatabaseOperation? {
        operation(database: source.database, collection: source.collection, chart: source.chart, query: source.query)
    }
}
