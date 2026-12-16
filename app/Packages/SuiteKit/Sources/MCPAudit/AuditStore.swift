import Foundation
import GRDB
import SuiteStorage

/// The append-only audit log in the app's GRDB database.
///
/// SQLite triggers reject every UPDATE, and every DELETE except inside `purge`, which flips a
/// guard row for the duration of its own transaction.
public final class AuditStore: Sendable {
    /// Arguments longer than this (in UTF-8 bytes) are truncated.
    public static let argumentLimit = 4096
    /// Every other text a record holds (names, ids, namespaces, codes) is truncated at this many UTF-8 bytes: peers
    /// choose most of them, and the log keeps what it's given for 90 days.
    public static let fieldLimit = 512
    /// Default retention.
    public static let defaultRetention: Duration = .seconds(90 * 24 * 60 * 60)

    /// Add these to the app's migration list (after its own; never edit them once shipped).
    public static let migrations: [AppDatabase.Migration] = [
        AppDatabase.Migration("mcp-audit-v1") { db in
            try db.execute(
                sql: """
                    CREATE TABLE mcp_audit_event (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        ts INTEGER NOT NULL,
                        client_name TEXT NOT NULL,
                        client_version TEXT,
                        verified_identity TEXT,
                        transport TEXT NOT NULL,
                        connection_id TEXT,
                        namespace TEXT,
                        method TEXT NOT NULL,
                        tool TEXT,
                        arguments TEXT,
                        decision TEXT NOT NULL,
                        item_count INTEGER,
                        duration_ms INTEGER NOT NULL,
                        error_code TEXT
                    );
                    CREATE INDEX mcp_audit_event_ts ON mcp_audit_event(ts);
                    CREATE INDEX mcp_audit_event_client ON mcp_audit_event(client_name, ts);
                    CREATE INDEX mcp_audit_event_connection ON mcp_audit_event(connection_id, ts);
                    CREATE TABLE mcp_audit_guard (
                        id INTEGER PRIMARY KEY CHECK (id = 1),
                        purging INTEGER NOT NULL
                    );
                    INSERT INTO mcp_audit_guard (id, purging) VALUES (1, 0);
                    CREATE TRIGGER mcp_audit_event_no_update BEFORE UPDATE ON mcp_audit_event
                    BEGIN SELECT RAISE(ABORT, 'the audit log is append-only'); END;
                    CREATE TRIGGER mcp_audit_event_no_delete BEFORE DELETE ON mcp_audit_event
                    WHEN (SELECT purging FROM mcp_audit_guard WHERE id = 1) = 0
                    BEGIN SELECT RAISE(ABORT, 'the audit log is append-only'); END;
                    """)
        }
    ]

    private let database: AppDatabase
    private let now: @Sendable () -> Date

    /// - Parameter now: wall-clock source for retention; injected by tests.
    public init(database: AppDatabase, now: @escaping @Sendable () -> Date = { Date() }) {
        self.database = database
        self.now = now
    }

    /// Appends a record and returns it with its id.
    @discardableResult
    public func append(_ record: AuditRecord) async throws -> AuditRecord {
        var record = record
        record.arguments = record.arguments.map { Self.truncate($0, limit: Self.argumentLimit) }
        func field(_ text: String) -> String { Self.truncate(text, limit: Self.fieldLimit) }
        record.clientName = field(record.clientName)
        record.clientVersion = record.clientVersion.map(field)
        record.verifiedIdentity = record.verifiedIdentity.map(field)
        record.transport = field(record.transport)
        record.connectionID = record.connectionID.map(field)
        record.namespace = record.namespace.map(field)
        record.method = field(record.method)
        record.tool = record.tool.map(field)
        record.errorCode = record.errorCode.map(field)
        let stored = record
        let id = try await database.writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO mcp_audit_event (ts, client_name, client_version, verified_identity, transport,
                        connection_id, namespace, method, tool, arguments, decision, item_count, duration_ms, error_code)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    Self.milliseconds(stored.timestamp), stored.clientName, stored.clientVersion,
                    stored.verifiedIdentity, stored.transport, stored.connectionID, stored.namespace, stored.method,
                    stored.tool, stored.arguments, stored.decision.rawValue, stored.itemCount,
                    stored.durationMilliseconds, stored.errorCode,
                ])
            return db.lastInsertedRowID
        }
        record.id = id
        return record
    }

    /// Records matching `query`, newest first.
    public func records(matching query: AuditQuery = AuditQuery()) async throws -> [AuditRecord] {
        try await database.writer.read { db in
            let (whereClause, arguments) = try Self.filter(query, in: db)
            var allArguments = arguments
            allArguments += [query.limit, query.offset]
            let sql = "SELECT * FROM mcp_audit_event\(whereClause) ORDER BY ts DESC, id DESC LIMIT ? OFFSET ?"
            return try Row.fetchAll(db, sql: sql, arguments: allArguments).map(Self.record(from:))
        }
    }

    /// Number of records matching `query` (ignoring its limit and offset).
    public func count(matching query: AuditQuery = AuditQuery()) async throws -> Int {
        try await database.writer.read { db in
            let (whereClause, arguments) = try Self.filter(query, in: db)
            return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM mcp_audit_event\(whereClause)", arguments: arguments)
                ?? 0
        }
    }

    /// Whether `name` contains `text`, ignoring case in every script (SQLite's `lower()` only folds ASCII, so "ÉVA"
    /// wouldn't find "éva").
    public static func clientName(_ name: String, contains text: String) -> Bool {
        name.range(of: text, options: [.caseInsensitive]) != nil
    }

    /// Up to this many matching names are looked up through the client index; more are matched row by row.
    static let maxIndexedClientNames = 500

    /// Deletes records older than `retention`. Returns how many were removed.
    @discardableResult
    public func purge(olderThan retention: Duration = AuditStore.defaultRetention) async throws -> Int {
        let seconds = Double(retention.components.seconds)
        let cutoff = Self.milliseconds(now().addingTimeInterval(-seconds))
        return try await database.writer.write { db in
            try db.execute(sql: "UPDATE mcp_audit_guard SET purging = 1 WHERE id = 1")
            try db.execute(sql: "DELETE FROM mcp_audit_event WHERE ts < ?", arguments: [cutoff])
            let removed = db.changesCount
            try db.execute(sql: "UPDATE mcp_audit_guard SET purging = 0 WHERE id = 1")
            return removed
        }
    }

    /// CSV of the records matching `query`, newest first, with a header row.
    public func exportCSV(matching query: AuditQuery = AuditQuery(limit: Int.max)) async throws -> String {
        AuditCSV.render(try await records(matching: query))
    }

    // MARK: - Helpers

    /// Truncates UTF-8 text to at most `limit` bytes on a character boundary, marking the cut.
    public static func truncate(_ text: String, limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        let marker = "…[truncated]"
        let budget = max(0, limit - marker.utf8.count)
        var result = ""
        var used = 0
        for character in text {
            let size = character.utf8.count
            guard used + size <= budget else { break }
            result.append(character)
            used += size
        }
        return result + marker
    }

    static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private static func filter(_ query: AuditQuery, in db: Database) throws -> (String, StatementArguments) {
        var clauses: [String] = []
        var arguments: StatementArguments = []
        if let clientName = query.clientName {
            // Part of the name, ignoring case: people type "claude", not "Claude Code". The few distinct names come
            // from the client index and are matched in Swift (Unicode case folding); the rows are then found by
            // name through the same index. A flood of distinct names falls back to matching row by row.
            let names = try String.fetchAll(db, sql: "SELECT DISTINCT client_name FROM mcp_audit_event")
            let matching = names.filter { Self.clientName($0, contains: clientName) }
            if matching.count <= maxIndexedClientNames {
                let placeholders = Array(repeating: "?", count: matching.count).joined(separator: ", ")
                clauses.append(matching.isEmpty ? "0" : "client_name IN (\(placeholders))")
                arguments += StatementArguments(matching)
            } else {
                db.add(function: clientNameContains)
                clauses.append("\(clientNameContains.name)(client_name, ?)")
                arguments += [clientName]
            }
        }
        if let connectionID = query.connectionID {
            clauses.append("connection_id = ?")
            arguments += [connectionID]
        }
        if !query.decisions.isEmpty {
            let decisions = query.decisions.map(\.rawValue).sorted()
            clauses.append("decision IN (\(Array(repeating: "?", count: decisions.count).joined(separator: ", ")))")
            arguments += StatementArguments(decisions)
        }
        if let from = query.from {
            clauses.append("ts >= ?")
            arguments += [milliseconds(from)]
        }
        if let until = query.until {
            clauses.append("ts < ?")
            arguments += [milliseconds(until)]
        }
        let whereClause = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
        return (whereClause, arguments)
    }

    /// `clientName(_:contains:)` in SQL, for the row-by-row fallback.
    private static let clientNameContains = DatabaseFunction(
        "suite_audit_client_contains", argumentCount: 2, pure: true
    ) { values in
        guard let name = String.fromDatabaseValue(values[0]), let text = String.fromDatabaseValue(values[1]) else {
            return false
        }
        return clientName(name, contains: text)
    }

    private static func record(from row: Row) -> AuditRecord {
        let milliseconds: Int64 = row["ts"]
        let decision: String = row["decision"]
        return AuditRecord(
            id: row["id"], timestamp: Date(timeIntervalSince1970: Double(milliseconds) / 1000),
            clientName: row["client_name"], clientVersion: row["client_version"],
            verifiedIdentity: row["verified_identity"], transport: row["transport"],
            connectionID: row["connection_id"], namespace: row["namespace"], method: row["method"],
            tool: row["tool"], arguments: row["arguments"], decision: AuditDecision(rawValue: decision) ?? .error,
            itemCount: row["item_count"], durationMilliseconds: row["duration_ms"], errorCode: row["error_code"])
    }
}

/// CSV rendering for audit exports.
public enum AuditCSV {
    public static let header = [
        "timestamp", "client", "client_version", "verified_identity", "transport", "connection", "namespace",
        "method", "tool", "arguments", "decision", "item_count", "duration_ms", "error_code",
    ]

    /// Renders records as RFC 4180 CSV (CRLF line endings).
    public static func render(_ records: [AuditRecord]) -> String {
        let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        var lines = [header.joined(separator: ",")]
        for record in records {
            let fields: [String?] = [
                format.format(record.timestamp), record.clientName, record.clientVersion, record.verifiedIdentity,
                record.transport, record.connectionID, record.namespace, record.method, record.tool, record.arguments,
                record.decision.rawValue, record.itemCount.map(String.init),
                String(record.durationMilliseconds), record.errorCode,
            ]
            lines.append(fields.map { escape($0 ?? "") }.joined(separator: ","))
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    /// Quotes a field when needed, and defuses spreadsheet formulas: the values come from
    /// untrusted clients, so a leading `=`, `+`, `-`, `@`, tab or CR gets a `'` prefix.
    public static func escape(_ field: String) -> String {
        var value = field
        if let first = value.unicodeScalars.first, "=+-@\t\r".unicodeScalars.contains(first) {
            value = "'" + value
        }
        // Bytes, not Characters: "\r\n" is one Character that equals neither "\r" nor "\n".
        guard value.utf8.contains(where: { $0 == UInt8(ascii: ",") || $0 == 0x22 || $0 == 0x0A || $0 == 0x0D }) else {
            return value
        }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
