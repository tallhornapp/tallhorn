import BSONCore
import Foundation
import SuiteCore

/// Which environment a connection points at. Drives the environment badge and write confirmations.
public enum ConnectionEnvironment: String, CaseIterable, Sendable, Codable {
    case none, development, staging, production
}

/// A saved connection (CONN-01…08, CONN-17). Secrets are never stored here: saved profiles hold a
/// credential-free URI template and the password lives in the Keychain (CONN-06).
public struct ConnectionProfile: Identifiable, Hashable, Sendable, Codable {
    public let id: UUID
    public var name: String
    public var uri: String
    /// `.production` is the production flag (CONN-08): red bar, confirmed writes, capped agent access.
    public var environment: ConnectionEnvironment
    /// Sidebar folder; nil = top level (CONN-08).
    public var folder: String?
    public var color: ConnectionColor
    /// Bison refuses every write, from the UI and from agents (CONN-17).
    public var isReadOnly: Bool
    /// What AI agents may do with this connection (SPEC §6.2). New connections are blocked.
    public var agentLevel: AgentLevel
    /// The databases agents may use (MCP-02); nil = all of them.
    public var agentDatabases: [String]?
    /// Security-scoped bookmarks for the files the URI names (CA file, client certificate) and the SSH key and config
    /// files, by path: under the App Sandbox they're the only way to open those files again after relaunch (CONN-04).
    public var fileBookmarks: [String: Data]
    /// The SSH tunnel the connection goes through (CONN-16); nil connects directly.
    public var ssh: SSHSettings?

    public init(
        id: UUID = UUID(), name: String, uri: String, environment: ConnectionEnvironment = .none,
        folder: String? = nil, color: ConnectionColor = .none, isReadOnly: Bool = false,
        agentLevel: AgentLevel = .blocked, agentDatabases: [String]? = nil, fileBookmarks: [String: Data] = [:],
        ssh: SSHSettings? = nil
    ) {
        self.agentDatabases = agentDatabases
        self.fileBookmarks = fileBookmarks
        self.ssh = ssh
        self.id = id
        self.name = name
        self.uri = uri
        self.environment = environment
        self.folder = folder
        self.color = color
        self.isReadOnly = isReadOnly
        self.agentLevel = agentLevel
    }

    public var isProduction: Bool { environment == .production }

    /// Host part of the URI for display (credentials removed), e.g. "cluster0.mongodb.net".
    public var displayHost: String {
        guard let schemeEnd = uri.range(of: "://") else { return uri }
        // The hosts end at the first "/" or "?", as the driver reads them: an "@" after that (in an option's value)
        // isn't the end of the credentials, and must not make another host's name the one that's shown.
        var hosts = uri[schemeEnd.upperBound...].prefix { $0 != "/" && $0 != "?" }
        if let at = hosts.lastIndex(of: "@") { hosts = hosts[hosts.index(after: at)...] }
        return String(hosts)
    }
}

/// A connection's tag color (CONN-08). Production uses red regardless.
public enum ConnectionColor: String, CaseIterable, Sendable, Codable {
    case none, red, orange, yellow, green, blue, purple, gray
}

/// Per-connection agent access level (SPEC §6.2, D4).
public enum AgentLevel: String, CaseIterable, Sendable, Codable, Comparable {
    case blocked, showInApp, read, readWrite

    private var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    public static func < (lhs: AgentLevel, rhs: AgentLevel) -> Bool { lhs.rank < rhs.rank }

    public var displayName: String {
        switch self {
        case .blocked: String(localized: "catalog.blocked", defaultValue: "Blocked")
        case .showInApp: String(localized: "catalog.showInApp", defaultValue: "Show in App")
        case .read: String(localized: "catalog.read", defaultValue: "Read")
        case .readWrite: String(localized: "catalog.readWrite", defaultValue: "Read-Write")
        }
    }
}

public struct DatabaseInfo: Hashable, Sendable {
    public var name: String
    public var sizeOnDisk: Int64?

    public init(name: String, sizeOnDisk: Int64? = nil) {
        self.name = name
        self.sizeOnDisk = sizeOnDisk
    }
}

public struct CollectionInfo: Hashable, Sendable {
    public enum Kind: String, Sendable, Hashable { case collection, view, timeseries }

    public var name: String
    public var kind: Kind
    /// Options such as capped, validation and collation (UI-08).
    public var properties: CollectionProperties

    public init(name: String, kind: Kind = .collection, properties: CollectionProperties = CollectionProperties()) {
        self.name = name
        self.kind = kind
        self.properties = properties
    }

    /// Builds a `CollectionInfo` from a `listCollections` entry.
    public init?(listCollectionsEntry entry: BSONDocument) {
        guard case .string(let name)? = entry["name"] else { return nil }
        let kind: Kind =
            switch entry["type"] {
            case .string("view")?: .view
            case .string("timeseries")?: .timeseries
            default: .collection
            }
        self.init(name: name, kind: kind, properties: CollectionProperties(listCollectionsEntry: entry))
    }
}

/// An open connection to one deployment. Implementations: the live libmongoc-backed client
/// (BisonDriver, M1) and `InMemoryDatabaseConnector` for tests, previews and demo mode.
///
/// Every call that reaches the server carries a server-side time limit (`maxTimeMS`; 0 means none). Callers pass the
/// user's query setting where there is one: a write stopped at a limit nobody chose (a fixed 60 s) can be left half
/// applied. The overloads without one in the extension below use `FindQuery.defaultMaxTimeMS`.
public protocol DatabaseClient: Sendable {
    func listDatabases() async throws -> [DatabaseInfo]
    func listCollections(in database: String, maxTimeMS: Int32) async throws -> [CollectionInfo]
    /// One page of a find. Implementations fetch `limit + 1` to fill `hasMore`.
    func find(_ query: FindQuery, in namespace: MongoNamespace) async throws -> DocumentPage
    /// Fast, metadata-based count (may be approximate; never scans).
    func estimatedCount(of namespace: MongoNamespace, maxTimeMS: Int32) async throws -> Int64
    /// Exact count of documents matching `filter` (DOC-05: explicit, cancellable, time-limited), comparing strings
    /// under `collation` like the query it counts (a case-insensitive collation matches "a" and "A" alike).
    func count(_ filter: BSONDocument, in namespace: MongoNamespace, collation: BSONDocument?, maxTimeMS: Int32)
        async throws -> Int64
    /// Up to `size` pseudo-random documents, as `[{ $sample: { size } }]` returns them (SCH-01 schema
    /// sampling). Fewer when the collection is smaller; empty for a missing collection.
    func sample(_ size: Int, in namespace: MongoNamespace) async throws -> [BSONDocument]

    // MARK: Writes (EDT-03…05). Callers apply ConfirmationPolicy first; read-only connections never get here.

    /// Inserts documents (an `_id` is generated when missing) and returns their `_id`s in order.
    func insert(_ documents: [BSONDocument], into namespace: MongoNamespace, maxTimeMS: Int32) async throws
        -> [BSONValue]
    /// `updateOne`/`updateMany` with an update document (`$set`, `$unset`, …). Refuses anything
    /// `WriteDocumentRules.checkUpdate` refuses.
    func update(
        _ filter: BSONDocument, with update: BSONDocument, in namespace: MongoNamespace, multi: Bool, maxTimeMS: Int32
    ) async throws -> WriteResult
    /// `replaceOne`. Refuses anything `WriteDocumentRules.checkReplacement` refuses.
    func replace(
        _ filter: BSONDocument, with replacement: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> WriteResult
    /// `updateOne` with an update pipeline (`u: [ … ]`), for fields a path can't address (`DocumentWrite.pipeline`).
    /// Refuses anything `WriteDocumentRules.checkPipeline` refuses.
    func update(
        _ filter: BSONDocument, pipeline: [BSONDocument], in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> WriteResult
    /// `deleteOne`/`deleteMany`; returns how many documents were deleted.
    func delete(_ filter: BSONDocument, in namespace: MongoNamespace, multi: Bool, maxTimeMS: Int32) async throws
        -> Int64

    // MARK: Aggregation, indexes, explain, export (M5)

    /// Runs a pipeline and returns up to `options.limit` results (AGG-02/04). Write stages must be vetted first.
    func aggregate(_ pipeline: [BSONDocument], in namespace: MongoNamespace, options: AggregateOptions) async throws
        -> [BSONDocument]
    /// Indexes with their options, sizes and usage (IDX-01).
    func listIndexes(in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> [IndexInfo]
    /// Creates an index (IDX-02) and returns its name.
    func createIndex(keys: BSONDocument, options: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32)
        async throws -> String
    func dropIndex(named name: String, in namespace: MongoNamespace, maxTimeMS: Int32) async throws
    /// Hides or unhides an index from the planner (`collMod`, MongoDB 4.4+).
    func setIndexHidden(_ hidden: Bool, named name: String, in namespace: MongoNamespace, maxTimeMS: Int32)
        async throws
    /// `explain` with `executionStats` for a find or a pipeline (EXP-01); the raw server output. `executionStats`
    /// runs the query, so it takes as long as the query does.
    func explain(_ target: ExplainTarget, in namespace: MongoNamespace, maxTimeMS: Int32) async throws
        -> BSONDocument
    /// Streams every result in batches (IO-01 export). Returns the number of documents read.
    func stream(
        _ target: ExplainTarget, in namespace: MongoNamespace, batchSize: Int,
        _ body: ([BSONDocument]) async throws -> Void
    ) async throws -> Int
    func close() async

    // MARK: Statistics (UI-08)

    /// A collection's sizes and index totals. Throws `StatsNotAllowed` when the user lacks the privilege.
    func collectionStats(of namespace: MongoNamespace, maxTimeMS: Int32) async throws -> CollectionStats
    /// A database's totals (`dbStats`). Throws `StatsNotAllowed` when the user lacks the privilege.
    func databaseStats(_ database: String, maxTimeMS: Int32) async throws -> DatabaseStats
    func stream(
        _ target: ExplainTarget, in namespace: MongoNamespace, batchSize: Int, maxTimeMS: Int32?,
        _ body: ([BSONDocument]) async throws -> Void
    ) async throws -> Int
    /// Cursors read batch by batch on one connection (Query Builder scripts, QRY-10).
    func cursorSession() -> any CursorSession
    /// Whether any server can take reads, as the driver's background monitors see it: the current answer, then each
    /// change, until the client closes. The driver reconnects by itself when a server comes back.
    func serverReachability() -> AsyncStream<Bool>
    /// A collection's indexes as `listIndexes` gives them, without sizes or usage: what they are (a TTL index), not how
    /// they're used. One round trip.
    func indexSpecs(in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> [IndexInfo]
    /// The sharded collections of `database`, from the cluster's catalog; none off a sharded cluster. Throws when the
    /// catalog can't be read (a user without access to `config`).
    func shardedCollections(in database: String, maxTimeMS: Int32) async throws -> Set<String>
}

extension DatabaseClient {
    /// `count` comparing strings exactly (no collation).
    public func count(_ filter: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> Int64 {
        try await count(filter, in: namespace, collation: nil, maxTimeMS: maxTimeMS)
    }

    /// `stream` with a server-side time limit (scripts set one with `cursor.maxTimeMS()`). Clients that can't pass
    /// one stream without it.
    public func stream(
        _ target: ExplainTarget, in namespace: MongoNamespace, batchSize: Int, maxTimeMS: Int32?,
        _ body: ([BSONDocument]) async throws -> Void
    ) async throws -> Int {
        try await stream(target, in: namespace, batchSize: batchSize, body)
    }

    /// `$collStats` through `aggregate`, for clients that don't have a better way.
    public func collectionStats(of namespace: MongoNamespace, maxTimeMS: Int32) async throws -> CollectionStats {
        let results = try await aggregate(
            CollectionStats.pipeline, in: namespace, options: AggregateOptions(maxTimeMS: maxTimeMS))
        return CollectionStats(collStatsResults: results)
    }

    /// Clients without a `dbStats` command report nothing; the overview then shows only per-collection numbers.
    public func databaseStats(_ database: String, maxTimeMS: Int32) async throws -> DatabaseStats {
        DatabaseStats()
    }

    /// Clients without background monitors report nothing.
    public func serverReachability() -> AsyncStream<Bool> { AsyncStream { $0.finish() } }

    public func indexSpecs(in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> [IndexInfo] {
        try await listIndexes(in: namespace, maxTimeMS: maxTimeMS)
    }

    /// Clients without a cluster catalog have no sharded collections.
    public func shardedCollections(in database: String, maxTimeMS: Int32) async throws -> Set<String> { [] }
}

/// The calls with the default time limit (`FindQuery.defaultMaxTimeMS`), for callers without a setting of their own:
/// catalog reads, and agents' tools, which keep their own caps.
extension DatabaseClient {
    public func listCollections(in database: String) async throws -> [CollectionInfo] {
        try await listCollections(in: database, maxTimeMS: FindQuery.defaultMaxTimeMS)
    }

    public func estimatedCount(of namespace: MongoNamespace) async throws -> Int64 {
        try await estimatedCount(of: namespace, maxTimeMS: FindQuery.defaultMaxTimeMS)
    }

    public func insert(_ documents: [BSONDocument], into namespace: MongoNamespace) async throws -> [BSONValue] {
        try await insert(documents, into: namespace, maxTimeMS: FindQuery.defaultMaxTimeMS)
    }

    public func update(_ filter: BSONDocument, with update: BSONDocument, in namespace: MongoNamespace, multi: Bool)
        async throws -> WriteResult
    {
        try await self.update(filter, with: update, in: namespace, multi: multi, maxTimeMS: FindQuery.defaultMaxTimeMS)
    }

    public func replace(_ filter: BSONDocument, with replacement: BSONDocument, in namespace: MongoNamespace)
        async throws -> WriteResult
    {
        try await replace(filter, with: replacement, in: namespace, maxTimeMS: FindQuery.defaultMaxTimeMS)
    }

    public func delete(_ filter: BSONDocument, in namespace: MongoNamespace, multi: Bool) async throws -> Int64 {
        try await delete(filter, in: namespace, multi: multi, maxTimeMS: FindQuery.defaultMaxTimeMS)
    }

    public func listIndexes(in namespace: MongoNamespace) async throws -> [IndexInfo] {
        try await listIndexes(in: namespace, maxTimeMS: FindQuery.defaultMaxTimeMS)
    }

    public func createIndex(keys: BSONDocument, options: BSONDocument, in namespace: MongoNamespace) async throws
        -> String
    {
        try await createIndex(keys: keys, options: options, in: namespace, maxTimeMS: FindQuery.defaultMaxTimeMS)
    }

    public func dropIndex(named name: String, in namespace: MongoNamespace) async throws {
        try await dropIndex(named: name, in: namespace, maxTimeMS: FindQuery.defaultMaxTimeMS)
    }

    public func setIndexHidden(_ hidden: Bool, named name: String, in namespace: MongoNamespace) async throws {
        try await setIndexHidden(hidden, named: name, in: namespace, maxTimeMS: FindQuery.defaultMaxTimeMS)
    }

    public func explain(_ target: ExplainTarget, in namespace: MongoNamespace) async throws -> BSONDocument {
        try await explain(target, in: namespace, maxTimeMS: FindQuery.defaultMaxTimeMS)
    }
}

/// Options for `aggregate`.
public struct AggregateOptions: Hashable, Sendable {
    public var allowDiskUse: Bool
    public var maxTimeMS: Int32
    /// Stop reading after this many results (previews); nil = all.
    public var limit: Int?
    /// Stop reading once the results read so far reach this many BSON bytes (the document that crosses it is
    /// kept, so callers can tell there's more); nil = no budget. Bounds memory for untrusted pipelines.
    public var maxBytes: Int?

    public init(
        allowDiskUse: Bool = false, maxTimeMS: Int32 = FindQuery.defaultMaxTimeMS, limit: Int? = nil,
        maxBytes: Int? = nil
    ) {
        self.allowDiskUse = allowDiskUse
        self.maxTimeMS = maxTimeMS
        self.limit = limit
        self.maxBytes = maxBytes
    }

    /// `documents` cut to the byte budget: everything up to and including the first document that reaches it.
    public func withinByteBudget(_ documents: [BSONDocument]) -> [BSONDocument] {
        documents.prefix(byteBudget: maxBytes)
    }
}

extension [BSONDocument] {
    /// Everything up to and including the first document whose running total of BSON bytes reaches `maxBytes`
    /// (nil, or not positive: all of them, as the live driver reads).
    func prefix(byteBudget maxBytes: Int?) -> [BSONDocument] {
        guard let maxBytes, maxBytes > 0 else { return self }
        var total = 0
        for (index, document) in enumerated() {
            total += document.byteCount
            if total >= maxBytes { return Array(prefix(index + 1)) }
        }
        return self
    }
}

/// What `update` and `replace` accept. The server applies an update document without operators as a replacement,
/// and a replacement with operators as an update, so either mix-up would rewrite documents in ways nobody asked for
/// (`updateOne(f, { plan: "pro" })` would keep only `_id` and `plan`). Every client refuses them before sending
/// anything, as mongosh and the drivers do.
public enum WriteDocumentRules {
    /// An update must be non-empty (`u: {}` replaces the document with an empty one) and use only operators.
    public static func checkUpdate(_ update: BSONDocument) throws(Problem) {
        guard !update.isEmpty else { throw emptyUpdate }
        guard update.keys.allSatisfy({ $0.hasPrefix("$") }) else { throw updateWithoutOperators }
    }

    /// A replacement's top-level fields can't be operators.
    public static func checkReplacement(_ replacement: BSONDocument) throws(Problem) {
        guard !replacement.keys.contains(where: { $0.hasPrefix("$") }) else { throw replacementWithOperators }
    }

    /// The stages an update pipeline may use (the server allows only these), one per stage document.
    public static let pipelineUpdateStages: Set<String> = [
        "$addFields", "$set", "$project", "$unset", "$replaceRoot", "$replaceWith",
    ]

    /// An update pipeline must have at least one stage, each a single update stage.
    public static func checkPipeline(_ pipeline: [BSONDocument]) throws(Problem) {
        guard !pipeline.isEmpty else { throw emptyUpdate }
        for stage in pipeline {
            guard stage.count == 1, let name = stage.keys.first, pipelineUpdateStages.contains(name) else {
                throw invalidPipelineStage
            }
        }
    }

    /// The server didn't recognise an operator of a pipeline update: `$getField`, `$setField` and `$unsetField`
    /// (for names a path can't address) need MongoDB 5.0, the rest of the field pipeline 4.2.
    public static func pipelineNeedsNewerServer(details: String?, fieldOperators: Bool = true) -> Problem {
        Problem(
            title: String(
                localized: "catalog.thisServerCantChange", defaultValue: "This server can't change fields like this one"
            ),
            message: fieldOperators
                ? String(
                    localized: "catalog.fieldsWhoseNamesContain",
                    defaultValue:
                        "Changing a field whose name contains a dot, starts with $ or is empty needs MongoDB 5.0 or later."
                )
                : String(
                    localized: "catalog.fieldOrderNeedsNewer",
                    defaultValue: "Adding fields in this order needs MongoDB 4.2 or later."),
            details: details)
    }

    /// Whether any of `values` uses `$getField`, `$setField` or `$unsetField` (MongoDB 5.0), at any depth.
    public static func usesFieldOperators(_ values: [BSONValue]) -> Bool {
        func search(_ value: BSONValue) -> Bool {
            switch value {
            case .document(let document), .array(let document):
                document.contains { ["$getField", "$setField", "$unsetField"].contains($0.key) || search($0.value) }
            default: false
            }
        }
        return values.contains(where: search)
    }

    public static let invalidPipelineStage = Problem(
        title: String(localized: "catalog.thisUpdatePipelineIsnt", defaultValue: "This update pipeline isn't valid"),
        message: String(
            localized: "catalog.eachStageOfAn",
            defaultValue:
                "Each stage of an update pipeline must be one of $addFields, $set, $project, $unset, $replaceRoot or $replaceWith."
        ))

    public static let emptyUpdate = Problem(
        title: String(localized: "catalog.theUpdateIsEmpty", defaultValue: "The update is empty"),
        message: String(
            localized: "catalog.addAnUpdateOperator",
            defaultValue: "Add at least one update operator, such as { $set: { … } }."))

    public static let updateWithoutOperators = Problem(
        title: String(
            localized: "catalog.thisUpdateWouldReplace", defaultValue: "This update would replace the whole document"),
        message: String(
            localized: "catalog.everyTopLevelFieldOf",
            defaultValue:
                "Every top-level field of an update must be an operator such as $set or $unset. To replace a document, use replaceOne."
        ))

    public static let replacementWithOperators = Problem(
        title: String(
            localized: "catalog.aReplacementCantContain", defaultValue: "A replacement can't contain update operators"),
        message: String(
            localized: "catalog.topLevelFieldsOfA",
            defaultValue:
                "Top-level fields of a replacement can't start with $. To change only some fields, use updateOne with $set."
        ))
}

/// A read operation to explain or stream.
public enum ExplainTarget: Hashable, Sendable {
    case find(FindQuery)
    case aggregate([BSONDocument], allowDiskUse: Bool = false)
}

/// One index (IDX-01).
public struct IndexInfo: Hashable, Sendable, Identifiable {
    public var name: String
    public var keys: BSONDocument
    public var isUnique: Bool
    public var isSparse: Bool
    public var partialFilter: BSONDocument?
    public var expireAfterSeconds: Int64?
    public var isHidden: Bool
    public var sizeBytes: Int64?
    /// `$indexStats` accesses.ops and accesses.since; nil when the server doesn't report them.
    public var usageCount: Int64?
    public var usageSince: Date?
    /// The full `listIndexes` entry (collation, weights, …).
    public var raw: BSONDocument
    public var id: String { name }

    public init(
        name: String, keys: BSONDocument, isUnique: Bool = false, isSparse: Bool = false,
        partialFilter: BSONDocument? = nil, expireAfterSeconds: Int64? = nil, isHidden: Bool = false,
        sizeBytes: Int64? = nil, usageCount: Int64? = nil, usageSince: Date? = nil, raw: BSONDocument = [:]
    ) {
        self.name = name
        self.keys = keys
        self.isUnique = isUnique
        self.isSparse = isSparse
        self.partialFilter = partialFilter
        self.expireAfterSeconds = expireAfterSeconds
        self.isHidden = isHidden
        self.sizeBytes = sizeBytes
        self.usageCount = usageCount
        self.usageSince = usageSince
        self.raw = raw
    }

    /// Builds an `IndexInfo` from a `listIndexes` entry.
    public init?(listIndexesEntry entry: BSONDocument) {
        guard case .string(let name)? = entry["name"], case .document(let keys)? = entry["key"] else { return nil }
        func flag(_ key: String) -> Bool { entry[key] == .bool(true) }
        var partial: BSONDocument?
        if case .document(let filter)? = entry["partialFilterExpression"] { partial = filter }
        // A double too big for Int64 (older servers stored whatever they were given) would trap if converted; it's
        // left unknown, and `raw` still has the server's value.
        self.init(
            name: name, keys: keys, isUnique: flag("unique"), isSparse: flag("sparse"), partialFilter: partial,
            expireAfterSeconds: ExplainSummarizer.integer(entry["expireAfterSeconds"]), isHidden: flag("hidden"),
            raw: entry)
    }
}
public struct WriteResult: Sendable, Hashable {
    public var matched: Int64
    public var modified: Int64

    public init(matched: Int64, modified: Int64) {
        self.matched = matched
        self.modified = modified
    }
}

/// Opens `DatabaseClient`s for saved connections.
public protocol DatabaseConnector: Sendable {
    func connect(to profile: ConnectionProfile) async throws -> any DatabaseClient
    /// "Test Connection" (CONN-05): reports each step as it starts and finishes, on the caller's actor.
    ///
    /// Returns only once the test is over and everything it opened is closed, so whatever it went through (an SSH
    /// tunnel) may be stopped then. A cancelled test stops before its next step; a step under way still finishes
    /// and closes what it opened first. Has a simple default.
    func test(_ profile: ConnectionProfile, report: (ConnectionTestStep) -> Void) async
}
