import BisonDomain
import Foundation
import GRDB
import SuiteStorage

/// Where executed queries are remembered, per connection and collection (QRY-04). Stored locally only.
///
/// Nonisolated so the database work runs on the store's own queue, never on the main actor.
nonisolated public protocol QueryHistoryStore: Sendable {
    /// Adds `entry`, or — when the latest entry in its namespace is the same query (same `fingerprint`) — updates
    /// that one's text, time, duration and count instead. Returns what is now stored (the existing `id` and pin
    /// state on a repeat). Unpinned entries beyond the store's retention limit are dropped, oldest first.
    @discardableResult
    func record(_ entry: QueryHistoryEntry) async throws -> QueryHistoryEntry

    /// Entries for one collection, pinned first, then newest first. `search` is free text matched as word
    /// prefixes against the query text (every word must match); empty or punctuation-only text matches all.
    func entries(connection: UUID, namespace: MongoNamespace, search: String, limit: Int) async throws
        -> [QueryHistoryEntry]

    func setPinned(_ isPinned: Bool, id: UUID) async throws

    func delete(_ id: UUID) async throws

    /// Removes a collection's history — or, with `namespace == nil`, the whole connection's (e.g. when the
    /// connection is deleted). Pinned entries stay unless `includingPinned`.
    func clear(connection: UUID, namespace: MongoNamespace?, includingPinned: Bool) async throws
}

extension QueryHistoryStore {
    /// Clears a collection's unpinned history.
    public func clear(connection: UUID, namespace: MongoNamespace) async throws {
        try await clear(connection: connection, namespace: namespace, includingPinned: false)
    }
}

/// Query history in the app database (`queryHistory` + its FTS5 index `queryHistory_fts`).
nonisolated public final class StoredQueryHistory: QueryHistoryStore {
    /// Unpinned entries kept per collection unless configured otherwise.
    public static let defaultRetention = 500

    private let database: AppDatabase
    private let retention: Int

    /// `database` must have been opened with `migrations` (alone or combined with other stores' lists).
    public init(database: AppDatabase, retention: Int = StoredQueryHistory.defaultRetention) {
        self.database = database
        self.retention = max(retention, 0)
    }

    public static func inMemory(retention: Int = defaultRetention) throws -> StoredQueryHistory {
        StoredQueryHistory(database: try .inMemory(migrations: migrations), retention: retention)
    }

    /// Only ever append: shipped migrations are never edited. Identifiers are prefixed so they can be combined
    /// with other stores' lists in one database.
    public static let migrations = [
        AppDatabase.Migration("v1-query-history") { db in
            try db.create(table: "queryHistory") { t in
                // An explicit INTEGER PRIMARY KEY: the FTS index refers to rows by it, and VACUUM may renumber
                // an implicit rowid.
                t.autoIncrementedPrimaryKey("seq")
                t.column("id", .text).notNull().unique()
                t.column("connectionID", .text).notNull()
                t.column("databaseName", .text).notNull()
                t.column("collectionName", .text).notNull()
                t.column("kind", .text).notNull()
                for column in textColumns { t.column(column, .text).notNull().defaults(to: "") }
                t.column("limitText", .text).notNull().defaults(to: "")
                t.column("skipText", .text).notNull().defaults(to: "")
                t.column("fingerprint", .text).notNull()
                t.column("executedAt", .datetime).notNull()
                t.column("durationMicroseconds", .integer)
                t.column("resultCount", .integer)
                t.column("isPinned", .boolean).notNull().defaults(to: false)
            }
            try db.create(
                index: "queryHistory_namespace", on: "queryHistory",
                columns: ["connectionID", "databaseName", "collectionName", "executedAt"])
            try FullTextSearch.createExternalContentIndex(
                "queryHistory_fts", on: "queryHistory", rowID: "seq", columns: textColumns, in: db)
        }
    ]

    /// The columns full-text search looks at.
    static let textColumns = ["filterText", "projectionText", "sortText", "collationText", "pipelineText"]

    private static let namespaceClause = "connectionID = ? AND databaseName = ? AND collectionName = ?"

    private static func namespaceArguments(_ connection: UUID, _ namespace: MongoNamespace) -> StatementArguments {
        [connection.uuidString, namespace.database, namespace.collection]
    }

    @discardableResult
    public func record(_ entry: QueryHistoryEntry) async throws -> QueryHistoryEntry {
        let retention = self.retention
        return try await database.asyncWrite { db in
            let latest = try Row.fetchOne(
                db,
                sql: """
                    SELECT id, fingerprint, isPinned FROM queryHistory WHERE \(Self.namespaceClause)
                    ORDER BY executedAt DESC, seq DESC LIMIT 1
                    """,
                arguments: Self.namespaceArguments(entry.connectionID, entry.namespace))
            let fingerprint = entry.fingerprint
            if let latest, latest["fingerprint"] == fingerprint, let id = UUID(uuidString: latest["id"]) {
                var repeated = entry
                repeated.id = id
                repeated.isPinned = latest["isPinned"]
                try db.execute(
                    sql: """
                        UPDATE queryHistory SET filterText = ?, projectionText = ?, sortText = ?, collationText = ?,
                            pipelineText = ?, limitText = ?, skipText = ?, executedAt = ?, durationMicroseconds = ?,
                            resultCount = ?
                        WHERE id = ?
                        """,
                    arguments: [
                        entry.filter, entry.projection, entry.sort, entry.collation, entry.pipeline, entry.limit,
                        entry.skip, entry.executedAt, entry.duration.map(Self.microseconds), entry.resultCount,
                        id.uuidString,
                    ])
                return repeated
            }
            try db.execute(
                sql: """
                    INSERT INTO queryHistory (id, connectionID, databaseName, collectionName, kind, filterText,
                        projectionText, sortText, collationText, pipelineText, limitText, skipText, fingerprint,
                        executedAt, durationMicroseconds, resultCount, isPinned)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    entry.id.uuidString, entry.connectionID.uuidString, entry.namespace.database,
                    entry.namespace.collection, entry.kind.rawValue, entry.filter, entry.projection, entry.sort,
                    entry.collation, entry.pipeline, entry.limit, entry.skip, fingerprint, entry.executedAt,
                    entry.duration.map(Self.microseconds), entry.resultCount, entry.isPinned,
                ])
            try Self.enforceRetention(retention, connection: entry.connectionID, namespace: entry.namespace, in: db)
            return entry
        }
    }

    public func entries(connection: UUID, namespace: MongoNamespace, search: String, limit: Int) async throws
        -> [QueryHistoryEntry]
    {
        var sql = "SELECT * FROM queryHistory WHERE \(Self.namespaceClause)"
        var arguments = Self.namespaceArguments(connection, namespace)
        if let pattern = FullTextSearch.pattern(for: search) {
            sql += " AND seq IN (SELECT rowid FROM queryHistory_fts WHERE queryHistory_fts MATCH ?)"
            arguments += [pattern]
        }
        sql += " ORDER BY isPinned DESC, executedAt DESC, seq DESC LIMIT ?"
        arguments += [max(limit, 0)]
        return try await database.asyncRead { [sql, arguments] db in
            try Row.fetchAll(db, sql: sql, arguments: arguments).compactMap(Self.entry(from:))
        }
    }

    public func setPinned(_ isPinned: Bool, id: UUID) async throws {
        let retention = self.retention
        try await database.asyncWrite { db in
            guard
                let row = try Row.fetchOne(
                    db, sql: "SELECT connectionID, databaseName, collectionName FROM queryHistory WHERE id = ?",
                    arguments: [id.uuidString]),
                let connection = UUID(uuidString: row["connectionID"])
            else { return }
            try db.execute(
                sql: "UPDATE queryHistory SET isPinned = ? WHERE id = ?", arguments: [isPinned, id.uuidString])
            // Unpinning can push a collection over the limit.
            let namespace = MongoNamespace(database: row["databaseName"], collection: row["collectionName"])
            try Self.enforceRetention(retention, connection: connection, namespace: namespace, in: db)
        }
    }

    public func delete(_ id: UUID) async throws {
        try await database.asyncWrite { db in
            try db.execute(sql: "DELETE FROM queryHistory WHERE id = ?", arguments: [id.uuidString])
        }
    }

    public func clear(connection: UUID, namespace: MongoNamespace?, includingPinned: Bool) async throws {
        var sql = "DELETE FROM queryHistory WHERE connectionID = ?"
        var arguments: StatementArguments = [connection.uuidString]
        if let namespace {
            sql += " AND databaseName = ? AND collectionName = ?"
            arguments += [namespace.database, namespace.collection]
        }
        if !includingPinned { sql += " AND isPinned = 0" }
        try await database.asyncWrite { [sql, arguments] db in try db.execute(sql: sql, arguments: arguments) }
    }

    private static func enforceRetention(
        _ retention: Int, connection: UUID, namespace: MongoNamespace, in db: Database
    ) throws {
        let arguments = namespaceArguments(connection, namespace)
        try db.execute(
            sql: """
                DELETE FROM queryHistory WHERE \(namespaceClause) AND isPinned = 0 AND seq NOT IN (
                    SELECT seq FROM queryHistory WHERE \(namespaceClause) AND isPinned = 0
                    ORDER BY executedAt DESC, seq DESC LIMIT ?)
                """,
            arguments: arguments + arguments + [retention])
    }

    private static func microseconds(_ duration: Duration) -> Int64 {
        let (seconds, attoseconds) = duration.components
        return seconds * 1_000_000 + attoseconds / 1_000_000_000_000
    }

    /// Rows that don't decode (corrupt ids, unknown kinds from a newer version) are skipped, not fatal.
    private static func entry(from row: Row) -> QueryHistoryEntry? {
        guard let id = UUID(uuidString: row["id"]), let connection = UUID(uuidString: row["connectionID"]),
            let kind = QueryHistoryEntry.Kind(rawValue: row["kind"])
        else { return nil }
        let micros: Int64? = row["durationMicroseconds"]
        return QueryHistoryEntry(
            id: id, connectionID: connection,
            namespace: MongoNamespace(database: row["databaseName"], collection: row["collectionName"]), kind: kind,
            filter: row["filterText"], projection: row["projectionText"], sort: row["sortText"],
            collation: row["collationText"], limit: row["limitText"], skip: row["skipText"],
            pipeline: row["pipelineText"], executedAt: row["executedAt"], duration: micros.map { .microseconds($0) },
            resultCount: row["resultCount"], isPinned: row["isPinned"])
    }
}
