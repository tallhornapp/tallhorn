import BSONCore
import BisonDomain
import Foundation
import MongoCore
import SuiteCore
import os

/// Connects to real deployments through libmongoc (docs/ARCHITECTURE.md §4.4).
///
/// Steps: resolve `mongodb+srv://` with the system resolver (falling back to libmongoc's own lookup), point TLS at
/// the exported system trust bundle, create the pool and run `hello` so failures surface at connect time.
public struct LiveDatabaseConnector: DatabaseConnector {
    public var resolver: any DNSResolver
    /// Where the TLS trust bundle is written; nil disables it (libmongoc then uses OpenSSL's empty default store).
    public var trustBundleURL: URL?
    public var serverSelectionTimeoutMS: Int32

    public init(
        resolver: any DNSResolver = SystemDNSResolver(), trustBundleURL: URL? = nil,
        serverSelectionTimeoutMS: Int32 = 10_000
    ) {
        self.resolver = resolver
        self.trustBundleURL = trustBundleURL
        self.serverSelectionTimeoutMS = serverSelectionTimeoutMS
    }

    public func connect(to profile: ConnectionProfile) async throws -> any DatabaseClient {
        let host = profile.displayHost
        let toOpen = try Self.uriToOpen(profile)
        let uri: String
        do {
            uri = try await resolvedURI(toOpen)
        } catch {
            throw Self.dnsProblem(error, host: host)
        }
        let pool: MongoPool
        do {
            let configuration = MongoPool.Configuration(
                caFile: try await Self.caFile(for: uri, trustBundleURL: trustBundleURL),
                serverSelectionTimeoutMS: serverSelectionTimeoutMS)
            pool = try await MongoPool.open(uri: uri, configuration: configuration)
        } catch let error as MongoError {
            throw Problem(
                title: String(
                    localized: "liveDatabaseConnector.theConnectionStringIsnt",
                    defaultValue: "The connection string isn't valid"),
                message: error.message,
                recoverySuggestion: String(
                    localized: "liveDatabaseConnector.checkTheFormatMongodb",
                    defaultValue: "Check the format: mongodb://host:port/?options"),
                details: error.description)
        }
        do {
            _ = try await pool.hello()
        } catch {
            await pool.close()
            let problem = LiveDatabaseClient.problem(for: error, host: host)
            guard var explained = problem as? Problem else { throw problem }
            // What Test Connection says, so the sidebar doesn't send a TLS failure to check the network (QA F-M2-7).
            if let mongo = error as? MongoError, let uri = try? MongoURI(parsing: profile.uri) {
                // Tagged: its next step names the connection string's authSource and mechanism, which agents don't
                // read (MCP-36).
                if mongo.isAuthenticationFailure { throw SignInFailure(Self.authProblem(mongo, host: host, uri: uri)) }
                explained = Self.connectProblem(mongo, host: host, uri: uri)
            }
            throw Self.throughTunnel(explained, error: error, profile: profile)
        }
        return LiveDatabaseClient(pool: pool, host: host)
    }

    /// The connection string to open: the profile's own, or its tunnel's (CONN-16). A connection set up with SSH
    /// never connects directly: without an open tunnel it fails.
    static func uriToOpen(_ profile: ConnectionProfile) throws(Problem) -> String {
        guard let ssh = profile.ssh else { return profile.uri }
        guard let port = ssh.forwardedPort else {
            throw Problem(
                title: String(
                    localized: "liveDatabaseConnector.tunnelNotOpen", defaultValue: "The SSH tunnel isn't open"),
                message: String(
                    localized: "liveDatabaseConnector.tunnelNotOpenMessage",
                    defaultValue: "This connection goes through an SSH server, so Tallhorn doesn't connect without it.")
            )
        }
        return try SSHForwarding.tunneledURI(profile.uri, localPort: port)
    }

    /// Through a tunnel, the SSH server reaches MongoDB, and TLS checks the certificate against 127.0.0.1: a failure to
    /// connect gets the next step that fits. Sign-in and server errors keep theirs.
    ///
    /// The next step names the MongoDB host but not the SSH server: agents read MongoDB's problems (scrubbed of its
    /// hosts), and nothing of the SSH layer reaches them (MCP-36). The user knows which server they set up.
    static func throughTunnel(_ problem: Problem, error: any Error, profile: ConnectionProfile) -> Problem {
        guard profile.ssh != nil, let mongo = error as? MongoError, mongo.domain == .client,
            !mongo.isAuthenticationFailure, let uri = try? MongoURI(parsing: profile.uri),
            let target = try? SSHForwarding.target(of: uri)
        else { return problem }
        var explained = problem
        let text = mongo.message.lowercased()
        if ["tls", "ssl", "certificate"].contains(where: text.contains), SSHForwarding.tlsChecksTunnelAddress(uri) {
            explained.recoverySuggestion = String(
                localized: "liveDatabaseConnector.tlsThroughTunnel",
                defaultValue:
                    "Through an SSH tunnel the certificate is checked against 127.0.0.1. If it's otherwise trusted, turn on Allow invalid host names in Edit Connection ▸ TLS."
            )
        } else {
            explained.recoverySuggestion = String(
                localized: "liveDatabaseConnector.checkSSHServerReachesTarget",
                defaultValue:
                    "Check that the SSH server can reach \(target.display), the host in the connection string, as it sees it."
            )
        }
        return explained
    }

    /// `mongodb+srv://` → seed list via dnssd. If the lookup itself fails (network, VPN), libmongoc gets the original
    /// URI and tries on its own. Records that break the spec's safety rules are an error the user sees, never a
    /// silent fallback.
    func resolvedURI(_ uri: String) async throws -> String {
        do {
            return try await SeedListResolver.resolve(uri, using: resolver)
        } catch let failure as SeedListResolver.Failure {
            throw failure
        } catch {
            return uri
        }
    }

    /// The CA file for a connection to `uri`: the trust bundle, exported afresh, when it uses TLS; nil otherwise (the
    /// export reads the keychain, which costs tens of milliseconds a connection doesn't need without TLS).
    static func caFile(for uri: String, trustBundleURL: URL?) async throws -> String? {
        guard trustBundleURL != nil else { return nil }
        // Off the caller's executor (the main actor for a sidebar connect): reading the URI starts libmongoc first.
        return try await DedicatedThread.run(name: "app.tallhorn.tls-bundle") {
            MongoPool.usesTLS(uri) ? try trustBundlePath(trustBundleURL) : nil
        }
    }

    /// Exports the trust bundle for a new connection. Trust settings change while Bison runs (a new corporate root,
    /// one marked Never Trust), so every new pool gets a fresh export; the file is rewritten only when it changed.
    /// Blocking (keychain enumeration and a file write): call off the main thread.
    static func trustBundlePath(_ trustBundleURL: URL?) throws -> String? {
        guard let trustBundleURL else { return nil }
        do {
            return try TLSTrustStore.writeBundle(to: trustBundleURL).path
        } catch let error where FileManager.default.isReadableFile(atPath: trustBundleURL.path) {
            // The keychain or the disk failed this time: the last export still verifies servers.
            logger.error("Couldn't refresh the TLS trust bundle: \(String(describing: error), privacy: .private)")
            return trustBundleURL.path
        }
    }

    private static let logger = Logger(subsystem: "app.tallhorn.driver", category: "tls")
}

/// A `DatabaseClient` over one `MongoPool`.
public struct LiveDatabaseClient: DatabaseClient {
    let pool: MongoPool
    let host: String

    public func listDatabases() async throws -> [DatabaseInfo] {
        let databases = try await mapErrors { try await pool.listDatabases() }
        return databases.compactMap { info in
            guard case .string(let name) = info["name"] else { return nil }
            return DatabaseInfo(name: name, sizeOnDisk: info["sizeOnDisk"].flatMap(Self.integer))
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func listCollections(in database: String, maxTimeMS: Int32) async throws -> [CollectionInfo] {
        let infos = try await mapErrors {
            try await pool.metadata.listCollections(database: database, options: OperationOptions(maxTimeMS: maxTimeMS))
        }
        return infos.compactMap(CollectionInfo.init(listCollectionsEntry:))
            .filter { !$0.name.hasPrefix("system.") }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func find(_ query: FindQuery, in namespace: MongoNamespace) async throws -> DocumentPage {
        var options: [(String, BSONValue)] = [("limit", .int64(Int64(query.limit) + 1))]
        if query.skip > 0 { options.append(("skip", .int64(Int64(query.skip)))) }
        if let sort = query.sort { options.append(("sort", .document(sort))) }
        if let projection = query.projection { options.append(("projection", .document(projection))) }
        if let collation = query.collation { options.append(("collation", .document(collation))) }
        let findOptions = try BSONDocument(options)
        let budget = query.maxBytes.flatMap { $0 > 0 ? $0 : nil }
        let documents = try await mapErrors {
            try await pool.find(
                database: namespace.database, collection: namespace.collection, filter: query.filter,
                options: findOptions, limit: query.limit + 1, maxBytes: budget ?? 0,
                operation: OperationOptions(maxTimeMS: query.maxTimeMS))
        }
        // Reading stopped at the byte budget: more documents may follow.
        let hitByteBudget = budget.map { budget in documents.reduce(0) { $0 + $1.byteCount } >= budget } ?? false
        return DocumentPage(
            documents: Array(documents.prefix(query.limit)), skip: query.skip,
            hasMore: documents.count > query.limit || hitByteBudget)
    }

    public func estimatedCount(of namespace: MongoNamespace, maxTimeMS: Int32) async throws -> Int64 {
        try await mapErrors {
            // Tagged like every other request, so it can be found and stopped by its comment (QA F-M7-6).
            try await pool.metadata.estimatedDocumentCount(
                database: namespace.database, collection: namespace.collection,
                options: OperationOptions(
                    maxTimeMS: maxTimeMS, comment: OperationOptions.uniqueComment(prefix: "tallhorn:estimate")))
        }
    }

    public func count(_ filter: BSONDocument, in namespace: MongoNamespace, collation: BSONDocument?, maxTimeMS: Int32)
        async throws -> Int64
    {
        // countDocuments semantics: $match + $group, which (unlike the `count` command) is exact on sharded clusters.
        let pipeline = BSONDocument(array: [
            .document(["$match": .document(filter)]),
            .document(["$group": .document(["_id": 1, "n": .document(["$sum": 1])])]),
        ])
        let options: BSONDocument = collation.map { ["collation": .document($0)] } ?? [:]
        let result = try await mapErrors {
            try await pool.aggregate(
                database: namespace.database, collection: namespace.collection, pipeline: pipeline, options: options,
                operation: OperationOptions(maxTimeMS: maxTimeMS))
        }
        return result.first?["n"].flatMap(Self.integer) ?? 0
    }

    public func sample(_ size: Int, in namespace: MongoNamespace) async throws -> [BSONDocument] {
        guard size > 0 else { return [] }
        let pipeline = BSONDocument(array: [.document(["$sample": .document(["size": .int64(Int64(size))])])])
        return try await mapErrors {
            try await pool.aggregate(
                database: namespace.database, collection: namespace.collection, pipeline: pipeline,
                operation: OperationOptions(
                    maxTimeMS: 15_000, comment: OperationOptions.uniqueComment(prefix: "tallhorn:schema")))
        }
    }

    // MARK: Writes

    public func insert(_ documents: [BSONDocument], into namespace: MongoNamespace, maxTimeMS: Int32) async throws
        -> [BSONValue]
    {
        // Ids are assigned here (as drivers do) so the caller learns them without a round trip.
        let prepared = try documents.map { document -> BSONDocument in
            guard document["_id"] == nil else { return document }
            return try BSONDocument([("_id", .objectId(.generate()))] + document.map { ($0.key, $0.value) })
        }
        // In order, one batch after another: an ordered insert stops at the first failure, as in one command.
        var inserted: Int64 = 0
        for batch in Self.insertBatches(prepared) {
            let command = try BSONDocument([
                ("insert", .string(namespace.collection)),
                ("documents", .array(BSONDocument(array: batch.map { .document($0) }))),
                ("ordered", .bool(true)),
            ])
            let reply: BSONDocument
            do {
                reply = try await pool.writeCommand(
                    command, database: namespace.database, operation: Self.writeOperation(maxTimeMS: maxTimeMS))
            } catch {
                throw Self.insertFailure(
                    error, inserted: inserted, of: prepared.count, cancelled: Task.isCancelled, host: host)
            }
            let batchInserted = reply["n"].flatMap(Self.integer) ?? 0
            if let failure = Self.failure(inWriteReply: reply) {
                // An ordered batch stops at its first write error, so `n` is exact; a write-concern error leaves the
                // batch applied but unconfirmed.
                let confirmed = failure.domain == .writeConcern ? inserted : inserted + batchInserted
                throw Self.insertFailure(failure, inserted: confirmed, of: prepared.count, cancelled: false, host: host)
            }
            inserted += batchInserted
        }
        return prepared.compactMap { $0["_id"] }
    }

    /// The error for an insert whose batch failed after `inserted` of `total` documents went in for sure. What went in
    /// stays in: it says how much, so a retry doesn't insert it twice.
    ///
    /// - Cancelled before the batch was sent: `CancellationError` when nothing went in, otherwise the exact count.
    /// - Stopped after it was sent (cancel, time limit, connection, server): the batch's outcome is unknown, so "at
    ///   least" what went in before it.
    /// - A write-concern error: the batch went in but isn't confirmed, so "at least" too.
    /// - Any other failure stopped the batch where the server says: the exact count.
    static func insertFailure(_ error: any Error, inserted: Int64, of total: Int, cancelled: Bool, host: String)
        -> any Error
    {
        if error is CancellationError {
            return inserted > 0 ? InterruptedWrite.cancelledBetweenBatches(inserted: inserted, of: total) : error
        }
        if let mongo = error as? MongoError, let cause = InterruptedWrite.cause(of: mongo, cancelled: cancelled) {
            return InterruptedWrite.problem(
                WriteKind(operation: .insert, affectsMany: total > 1), cause: cause, details: mongo.description,
                insertedAtLeast: inserted > 0 ? (inserted, total) : nil)
        }
        let explained = problem(for: error, host: host)
        guard var problem = explained as? Problem, inserted > 0 else { return explained }
        let partial =
            (error as? MongoError)?.domain == .writeConcern
            ? InterruptedWrite.atLeastInserted(inserted, of: total)
            : String(
                localized: "liveDatabaseConnector.insertedBeforeTheError",
                defaultValue: "\(inserted) of \(total) documents were inserted before this error.")
        problem.recoverySuggestion = [problem.recoverySuggestion, partial].compactMap { $0 }.joined(separator: " ")
        return problem
    }

    /// Bytes an array element adds around a document: its type byte, its index key (at most 6 digits) and the
    /// key's NUL.
    static let insertElementOverhead = 8

    /// `documents` split into insert commands the server accepts: at most `maxWriteBatchSize` (100,000) documents,
    /// and at most 16 MiB of them, since one command document can't be bigger (the server allows 16 KiB more for
    /// the command's own fields). A document over the limit goes on its own, and the server refuses it.
    static func insertBatches(
        _ documents: [BSONDocument], maxCount: Int = 100_000, maxBytes: Int = 16 * 1_024 * 1_024
    ) -> [ArraySlice<BSONDocument>] {
        var batches: [ArraySlice<BSONDocument>] = []
        var start = documents.startIndex
        var bytes = 0
        for index in documents.indices {
            let cost = documents[index].byteCount + insertElementOverhead
            if index > start, index - start == maxCount || bytes + cost > maxBytes {
                batches.append(documents[start..<index])
                (start, bytes) = (index, 0)
            }
            bytes += cost
        }
        if start < documents.endIndex { batches.append(documents[start...]) }
        return batches
    }

    public func update(
        _ filter: BSONDocument, with update: BSONDocument, in namespace: MongoNamespace, multi: Bool, maxTimeMS: Int32
    ) async throws -> WriteResult {
        // `u` without operators would replace the whole document, and `u: {}` would empty it.
        try WriteDocumentRules.checkUpdate(update)
        return try await sendUpdate(filter, .document(update), in: namespace, multi: multi, maxTimeMS: maxTimeMS)
    }

    /// The limits and tag of a write. The server stops it at `maxTimeMS`, the caller's limit (the user's setting): a
    /// long `updateMany` stopped any sooner would be left half applied.
    static func writeOperation(maxTimeMS: Int32) -> OperationOptions {
        OperationOptions(maxTimeMS: maxTimeMS, comment: OperationOptions.uniqueComment(prefix: "tallhorn:write"))
    }

    public func replace(
        _ filter: BSONDocument, with replacement: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> WriteResult {
        // `u` with operators would run as an update instead.
        try WriteDocumentRules.checkReplacement(replacement)
        return try await sendUpdate(filter, .document(replacement), in: namespace, multi: false, maxTimeMS: maxTimeMS)
    }

    public func update(
        _ filter: BSONDocument, pipeline: [BSONDocument], in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> WriteResult {
        try WriteDocumentRules.checkPipeline(pipeline)
        let stages = BSONValue.array(BSONDocument(array: pipeline.map { .document($0) }))
        let fieldOperators = WriteDocumentRules.usesFieldOperators([.document(filter), stages])
        return try await sendUpdate(
            filter, stages, in: namespace, multi: false, maxTimeMS: maxTimeMS,
            interpret: { Self.pipelineProblem(for: $0, fieldOperators: fieldOperators) })
    }

    /// An older server doesn't know `$getField`/`$setField`/`$unsetField` (5.0) or `$replaceWith` (4.2): it reports
    /// InvalidPipelineOperator (168, "Unrecognized expression") or 40324 ("Unrecognized pipeline stage name"), and a
    /// newer server still at an older feature compatibility version QueryFeatureNotAllowed (224).
    static func pipelineProblem(for error: MongoError, fieldOperators: Bool = true) -> Problem? {
        guard error.domain == .server, [168, 224, 40324].contains(error.code) else { return nil }
        return WriteDocumentRules.pipelineNeedsNewerServer(details: error.description, fieldOperators: fieldOperators)
    }

    /// The server applies `u` as an update when its keys are operators, as a pipeline when it's an array, and as a
    /// replacement otherwise. `interpret` can give a server error a more specific explanation than `problem(host:)`.
    private func sendUpdate(
        _ filter: BSONDocument, _ u: BSONValue, in namespace: MongoNamespace, multi: Bool, maxTimeMS: Int32,
        interpret: ((MongoError) -> Problem?)? = nil
    ) async throws -> WriteResult {
        let statement: BSONDocument = ["q": .document(filter), "u": u, "multi": .bool(multi)]
        let reply = try await write(
            try BSONDocument([
                ("update", .string(namespace.collection)),
                ("updates", .array(BSONDocument(array: [.document(statement)]))),
            ]), kind: WriteKind(operation: .update, affectsMany: multi), in: namespace, maxTimeMS: maxTimeMS,
            interpret: interpret)
        return WriteResult(
            matched: reply["n"].flatMap(Self.integer) ?? 0, modified: reply["nModified"].flatMap(Self.integer) ?? 0)
    }

    public func delete(_ filter: BSONDocument, in namespace: MongoNamespace, multi: Bool, maxTimeMS: Int32)
        async throws -> Int64
    {
        let statement: BSONDocument = ["q": .document(filter), "limit": .int32(multi ? 0 : 1)]
        let reply = try await write(
            try BSONDocument([
                ("delete", .string(namespace.collection)),
                ("deletes", .array(BSONDocument(array: [.document(statement)]))),
            ]), kind: WriteKind(operation: .delete, affectsMany: multi), in: namespace, maxTimeMS: maxTimeMS)
        return reply["n"].flatMap(Self.integer) ?? 0
    }

    // MARK: Aggregation, indexes, explain, export

    /// A pipeline with a write stage (`$out`/`$merge`) is a write: one stopped after it was sent says that some
    /// documents may already have been written.
    public func aggregate(_ pipeline: [BSONDocument], in namespace: MongoNamespace, options: AggregateOptions)
        async throws -> [BSONDocument]
    {
        let aggregateOptions: BSONDocument = options.allowDiskUse ? ["allowDiskUse": true] : [:]
        do {
            return try await pool.aggregate(
                database: namespace.database, collection: namespace.collection,
                pipeline: BSONDocument(array: pipeline.map { .document($0) }), options: aggregateOptions,
                limit: options.limit ?? 0, maxBytes: options.maxBytes ?? 0,
                operation: OperationOptions(
                    maxTimeMS: options.maxTimeMS, comment: OperationOptions.uniqueComment(prefix: "tallhorn:aggregate"))
            )
        } catch {
            throw pipelineFailure(error, pipeline: pipeline, in: namespace)
        }
    }

    /// `problem(for:)`, or for a pipeline that writes, what an interruption may have left behind.
    func pipelineFailure(_ error: any Error, pipeline: [BSONDocument], in namespace: MongoNamespace) -> any Error {
        guard !SafetyValidator.writeStages(in: pipeline, database: namespace.database).isEmpty else {
            return Self.problem(for: error, host: host)
        }
        return Self.writeFailure(
            error, kind: WriteKind(operation: .aggregate, affectsMany: true), cancelled: Task.isCancelled, host: host)
    }

    public func indexSpecs(in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> [IndexInfo] {
        try await mapErrors {
            try await pool.metadata.runCursorCommand(
                ["listIndexes": .string(namespace.collection)], database: namespace.database,
                operation: OperationOptions(maxTimeMS: maxTimeMS))
        }
        .compactMap(IndexInfo.init(listIndexesEntry:))
    }

    /// `config.collections` lists sharded collections, and since MongoDB 8.0 also unsharded ones it tracks
    /// (`unsplittable`). Off a sharded cluster it's empty or absent. Only this database's entries are read, and a
    /// sharded time-series collection is listed by its buckets (`system.buckets.<name>`), so it's named as the user
    /// sees it (QA review D8).
    public func shardedCollections(in database: String, maxTimeMS: Int32) async throws -> Set<String> {
        let ownNamespaces = "^" + NSRegularExpression.escapedPattern(for: database) + "\\."
        let entries = try await mapErrors {
            try await pool.metadata.runCursorCommand(
                [
                    "find": "collections",
                    "filter": [
                        "_id": ["$regex": .string(ownNamespaces)], "dropped": ["$ne": true],
                        "unsplittable": ["$ne": true],
                    ],
                    "projection": ["_id": 1],
                ], database: "config", operation: OperationOptions(maxTimeMS: maxTimeMS))
        }
        return Set(entries.compactMap { entry in Self.collectionName(entry["_id"], in: database) })
    }

    /// The collection a `config.collections` entry is for, when it's in `database`; a time series by its own name.
    static func collectionName(_ id: BSONValue?, in database: String) -> String? {
        guard case .string(let namespace)? = id else { return nil }
        let prefix = Array((database + ".").utf8)
        let bytes = Array(namespace.utf8)
        guard bytes.starts(with: prefix) else { return nil }
        let name = String(decoding: bytes.dropFirst(prefix.count), as: UTF8.self)
        let buckets = "system.buckets."
        return name.hasPrefix(buckets) ? String(name.dropFirst(buckets.count)) : name
    }

    public func listIndexes(in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> [IndexInfo] {
        let entries = try await mapErrors {
            try await pool.metadata.runCursorCommand(
                ["listIndexes": .string(namespace.collection)], database: namespace.database,
                operation: OperationOptions(maxTimeMS: maxTimeMS))
        }
        var indexes = entries.compactMap(IndexInfo.init(listIndexesEntry:))
        // Usage and sizes need extra privileges (and don't exist on every deployment): best effort.
        let usage =
            (try? await pool.metadata.aggregate(
                database: namespace.database, collection: namespace.collection,
                pipeline: BSONDocument(array: [["$indexStats": [:]]]), operation: OperationOptions(maxTimeMS: maxTimeMS)
            )) ?? []
        var sizes: BSONDocument = [:]
        if let stats = try? await pool.metadata.aggregate(
            database: namespace.database, collection: namespace.collection,
            pipeline: BSONDocument(array: [["$collStats": ["storageStats": [:]]]]),
            operation: OperationOptions(maxTimeMS: maxTimeMS)),
            case .document(let found)? = stats.first?[path: "storageStats.indexSizes"]
        {
            sizes = found
        }
        for index in indexes.indices {
            let name = indexes[index].name
            indexes[index].sizeBytes = sizes[name].flatMap(Self.integer)
            if let stat = usage.first(where: { $0["name"] == .string(name) }) {
                indexes[index].usageCount = stat[path: "accesses.ops"].flatMap(Self.integer)
                if case .date(let ms)? = stat[path: "accesses.since"] {
                    indexes[index].usageSince = Date(timeIntervalSince1970: Double(ms) / 1000)
                }
            }
        }
        return indexes
    }

    public func createIndex(
        keys: BSONDocument, options: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> String {
        let name: String =
            if case .string(let given)? = options["name"] { given } else { Self.defaultIndexName(keys) }
        var spec: [(String, BSONValue)] = [("key", .document(keys)), ("name", .string(name))]
        spec += options.filter { $0.key != "name" }.map { ($0.key, $0.value) }
        let command = try BSONDocument([
            ("createIndexes", .string(namespace.collection)),
            ("indexes", .array(BSONDocument(array: [.document(try BSONDocument(spec))]))),
        ])
        // A build can take hours: on a worker of its own, so browsing goes on meanwhile.
        try await indexCommand(command, in: namespace, maxTimeMS: maxTimeMS, ownWorker: true)
        return name
    }

    /// Index changes are writes (IDX-02): sent with the connection's write concern (`w: 1` for an unacknowledged one),
    /// and a `writeConcernError` fails them, so a change the deployment didn't confirm isn't reported as made.
    private func indexCommand(
        _ command: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32, ownWorker: Bool = false
    ) async throws {
        let reply: BSONDocument
        do {
            reply = try await pool.writeCommand(
                command, database: namespace.database,
                operation: OperationOptions(
                    maxTimeMS: maxTimeMS, comment: OperationOptions.uniqueComment(prefix: "tallhorn:index")),
                ownWorker: ownWorker)
        } catch let error as MongoError where Task.isCancelled && error.interruption == .interrupted {
            // Killing an index command stops it on the primary (a build is aborted), as a cancel says.
            throw CancellationError()
        } catch {
            throw Self.problem(for: error, host: host)
        }
        if let failure = Self.failure(inWriteReply: reply) { throw Self.problem(for: failure, host: host) }
    }

    /// The name MongoDB drivers generate: `field_1_other_-1`. Any number works (a script can pass `Infinity` or
    /// `1e20`); the server decides whether the key pattern is valid.
    static func defaultIndexName(_ keys: BSONDocument) -> String {
        keys.map { element in
            let (key, value) = (element.key, element.value)
            let direction: String =
                switch value {
                case .string(let text): text
                case .int32(let i): String(i)
                case .int64(let i): String(i)
                case .double(let d): Int64(exactly: d).map(String.init) ?? DisplayFormatter.preview(value)
                case .decimal128(let d): d.description
                default: ShellSyntax.render(value)
                }
            return "\(key)_\(direction)"
        }
        .joined(separator: "_")
    }

    public func dropIndex(named name: String, in namespace: MongoNamespace, maxTimeMS: Int32) async throws {
        let command = try BSONDocument([
            ("dropIndexes", .string(namespace.collection)), ("index", .string(name)),
        ])
        try await indexCommand(command, in: namespace, maxTimeMS: maxTimeMS)
    }

    public func setIndexHidden(_ hidden: Bool, named name: String, in namespace: MongoNamespace, maxTimeMS: Int32)
        async throws
    {
        let command = try BSONDocument([
            ("collMod", .string(namespace.collection)),
            ("index", .document(["name": .string(name), "hidden": .bool(hidden)])),
        ])
        try await indexCommand(command, in: namespace, maxTimeMS: maxTimeMS)
    }

    /// Explaining a pipeline with `executionStats` runs it, so a `$out` or `$merge` anywhere in it would write.
    /// Refused before anything is sent, whatever the caller checked (EXP-01).
    static var explainRefusesWriteStages: Problem {
        Problem(
            title: String(
                localized: "liveDatabaseConnector.explainRefusesWrites",
                defaultValue: "Pipelines that write can't be explained"),
            message: String(
                localized: "liveDatabaseConnector.explainRunsThePipeline",
                defaultValue:
                    "Explaining a pipeline runs it, so its $out or $merge stage would write to the database."),
            recoverySuggestion: String(
                localized: "liveDatabaseConnector.removeTheWriteStage",
                defaultValue: "Remove the $out or $merge stage to explain the rest of the pipeline."))
    }

    public func explain(_ target: ExplainTarget, in namespace: MongoNamespace, maxTimeMS: Int32) async throws
        -> BSONDocument
    {
        if case .aggregate(let pipeline, _) = target,
            !SafetyValidator.writeStages(in: pipeline, database: namespace.database).isEmpty
        {
            throw Self.explainRefusesWriteStages
        }
        var fields: [(String, BSONValue)]
        switch target {
        case .find(let query):
            fields = [("find", .string(namespace.collection)), ("filter", .document(query.filter))]
            if let projection = query.projection { fields.append(("projection", .document(projection))) }
            if let sort = query.sort { fields.append(("sort", .document(sort))) }
            if let collation = query.collation { fields.append(("collation", .document(collation))) }
            if query.skip > 0 { fields.append(("skip", .int64(Int64(query.skip)))) }
            if query.limit > 0 { fields.append(("limit", .int64(Int64(query.limit)))) }
        case .aggregate(let pipeline, let allowDiskUse):
            fields = [
                ("aggregate", .string(namespace.collection)),
                ("pipeline", .array(BSONDocument(array: pipeline.map { .document($0) }))),
                ("cursor", .document([:])), ("allowDiskUse", .bool(allowDiskUse)),
            ]
        }
        // The server stops `executionStats` at the explained command's own limit and ignores one on `explain` itself
        // (mongosh puts it in the same place).
        if maxTimeMS > 0 { fields.append(("maxTimeMS", .int32(maxTimeMS))) }
        let command = try BSONDocument([
            ("explain", .document(try BSONDocument(fields))), ("verbosity", "executionStats"),
        ])
        return try await mapErrors {
            try await pool.command(
                command, database: namespace.database,
                operation: OperationOptions(
                    maxTimeMS: maxTimeMS, comment: OperationOptions.uniqueComment(prefix: "tallhorn:explain")))
        }
    }

    public func stream(
        _ target: ExplainTarget, in namespace: MongoNamespace, batchSize: Int,
        _ body: ([BSONDocument]) async throws -> Void
    ) async throws -> Int {
        try await stream(target, in: namespace, batchSize: batchSize, maxTimeMS: nil, body)
    }

    public func stream(
        _ target: ExplainTarget, in namespace: MongoNamespace, batchSize: Int, maxTimeMS: Int32?,
        _ body: ([BSONDocument]) async throws -> Void
    ) async throws -> Int {
        let source: StreamSource
        switch target {
        case .find(let query):
            var options: [(String, BSONValue)] = []
            if let projection = query.projection { options.append(("projection", .document(projection))) }
            if let sort = query.sort { options.append(("sort", .document(sort))) }
            if let collation = query.collation { options.append(("collation", .document(collation))) }
            if query.skip > 0 { options.append(("skip", .int64(Int64(query.skip)))) }
            if query.limit > 0 { options.append(("limit", .int64(Int64(query.limit)))) }
            if let maxTimeMS, maxTimeMS > 0 { options.append(("maxTimeMS", .int64(Int64(maxTimeMS)))) }
            source = .find(filter: query.filter, options: try BSONDocument(options))
        case .aggregate(let pipeline, let allowDiskUse):
            var options: [(String, BSONValue)] = []
            if allowDiskUse { options.append(("allowDiskUse", true)) }
            if let maxTimeMS, maxTimeMS > 0 { options.append(("maxTimeMS", .int64(Int64(maxTimeMS)))) }
            source = .aggregate(
                pipeline: BSONDocument(array: pipeline.map { .document($0) }), options: try BSONDocument(options))
        }
        do {
            return try await pool.stream(
                database: namespace.database, collection: namespace.collection, source: source,
                batchSize: batchSize,
                operation: OperationOptions(
                    maxTimeMS: maxTimeMS ?? 0, comment: OperationOptions.uniqueComment(prefix: "tallhorn:stream")),
                body)
        } catch {
            guard case .aggregate(let pipeline, _) = target else { throw Self.problem(for: error, host: host) }
            throw pipelineFailure(error, pipeline: pipeline, in: namespace)
        }
    }

    /// Runs a write command with the connection's write concern (the URI's `w` and `wtimeoutMS`). `ok: 1` replies
    /// can still carry `writeErrors` (e.g. a duplicate key) or a `writeConcernError`; both throw. `interpret` can give
    /// a server error a more specific explanation than `problem(host:)`.
    private func write(
        _ command: BSONDocument, kind: WriteKind, in namespace: MongoNamespace, maxTimeMS: Int32,
        interpret: ((MongoError) -> Problem?)? = nil
    ) async throws -> BSONDocument {
        let reply: BSONDocument
        do {
            reply = try await pool.writeCommand(
                command, database: namespace.database, operation: Self.writeOperation(maxTimeMS: maxTimeMS))
        } catch {
            throw Self.writeFailure(error, kind: kind, cancelled: Task.isCancelled, host: host, interpret: interpret)
        }
        if let failure = Self.failure(inWriteReply: reply) {
            throw interpret?(failure) ?? Self.problem(for: failure, host: host)
        }
        return reply
    }

    /// The error for a write that failed: `CancellationError` when it was cancelled before it was sent (nothing
    /// happened), what may have been applied when it stopped after (`InterruptedWrite`), and otherwise the failure
    /// explained.
    static func writeFailure(
        _ error: any Error, kind: WriteKind, cancelled: Bool, host: String,
        interpret: ((MongoError) -> Problem?)? = nil
    ) -> any Error {
        guard let mongo = error as? MongoError else { return problem(for: error, host: host) }
        if let cause = InterruptedWrite.cause(of: mongo, cancelled: cancelled) {
            return InterruptedWrite.problem(kind, cause: cause, details: mongo.description)
        }
        return interpret?(mongo) ?? mongo.problem(host: host)
    }

    /// The failure an acknowledged write reply reports: its first write error, or else a write-concern error (the
    /// write may have been applied, but not confirmed the way the connection asks).
    static func failure(inWriteReply reply: BSONDocument) -> MongoError? {
        func failure(_ details: BSONDocument, domain: MongoError.Domain) -> MongoError {
            let message: String =
                if case .string(let text) = details["errmsg"] {
                    text
                } else {
                    String(localized: "liveDatabaseConnector.writeFailed", defaultValue: "Write failed")
                }
            let code = UInt32(clamping: details["code"].flatMap(Self.integer) ?? 0)
            // The write error itself, so its explanation can name the failing rule (`errInfo`) or value (`keyValue`).
            return MongoError(
                domain: domain, rawDomain: domain == .server ? 17 : 0, code: code, message: message, reply: details)
        }
        if case .array(let errors) = reply["writeErrors"], case .document(let first)? = errors.values.first {
            return failure(first, domain: .server)
        }
        if case .document(let concern) = reply["writeConcernError"] { return failure(concern, domain: .writeConcern) }
        return nil
    }

    public func cursorSession() -> any CursorSession { LiveCursorSession(pool: pool, host: host) }

    public func collectionStats(of namespace: MongoNamespace, maxTimeMS: Int32) async throws -> CollectionStats {
        let results = try await statsErrors {
            try await pool.aggregate(
                database: namespace.database, collection: namespace.collection,
                pipeline: BSONDocument(array: CollectionStats.pipeline.map { .document($0) }), options: [:],
                operation: OperationOptions(
                    maxTimeMS: maxTimeMS, comment: OperationOptions.uniqueComment(prefix: "tallhorn:stats")))
        }
        return CollectionStats(collStatsResults: results)
    }

    public func databaseStats(_ database: String, maxTimeMS: Int32) async throws -> DatabaseStats {
        let reply = try await statsErrors {
            try await pool.command(
                ["dbStats": 1, "scale": 1], database: database,
                operation: OperationOptions(
                    maxTimeMS: maxTimeMS, comment: OperationOptions.uniqueComment(prefix: "tallhorn:stats")))
        }
        return DatabaseStats(dbStatsReply: reply)
    }

    /// Like `mapErrors`, but a missing privilege becomes `StatsNotAllowed` so the overview stops asking.
    private func statsErrors<R>(_ body: () async throws -> R) async throws -> R {
        do {
            return try await body()
        } catch {
            throw Self.statsError(for: error, host: host)
        }
    }

    static func statsError(for error: any Error, host: String) -> any Error {
        if let error = error as? MongoError, error.domain == .server, error.code == 13 {
            return StatsNotAllowed(error.problem(host: host))
        }
        return problem(for: error, host: host)
    }

    public func close() async {
        await pool.close()
    }

    public func serverReachability() -> AsyncStream<Bool> { pool.reachability() }

    private func mapErrors<R>(_ body: () async throws -> R) async throws -> R {
        do {
            return try await body()
        } catch {
            throw Self.problem(for: error, host: host)
        }
    }

    static func problem(for error: any Error, host: String) -> any Error {
        switch error {
        case let error as MongoError: error.problem(host: host)
        case is CancellationError: error
        default: Problem.unexpected(error)
        }
    }

    static func integer(_ value: BSONValue) -> Int64? {
        switch value {
        case .int32(let v): Int64(v)
        case .int64(let v): v
        case .double(let v) where v.isFinite: Int64(exactly: v.rounded())
        default: nil
        }
    }
}
