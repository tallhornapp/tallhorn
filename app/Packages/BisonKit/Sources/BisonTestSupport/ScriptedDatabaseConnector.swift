import BSONCore
import BisonDomain
import Foundation
import Synchronization

/// A fake `DatabaseConnector` for feature-model tests: serves an in-memory catalog, counts calls,
/// can fail specific operations, and can hold `connect` open until the test releases it.
public final class ScriptedDatabaseConnector: DatabaseConnector, Sendable {
    public struct Calls: Sendable, Equatable {
        public var connect = 0
        /// URIs passed to `connect`, in order (credentials included — test data only).
        public var connectedURIs: [String] = []
        public var listDatabases = 0
        public var listCollections: [String] = []
        /// The time limit of each `listCollections`, in the same order as `listCollections`.
        public var listCollectionsTimeLimits: [Int32] = []
        public var finds: [FindQuery] = []
        /// The time limit of each `estimatedCount`.
        public var estimateTimeLimits: [Int32] = []
        public var counts: [BSONDocument] = []
        /// The collation of each `count`, in the same order as `counts`.
        public var countCollations: [BSONDocument?] = []
        public var samples: [SampleCall] = []
        public var writes: [WriteCall] = []
        /// The time limit of each write, in the same order as `writes`.
        public var writeTimeLimits: [Int32] = []
        public var aggregates: [[BSONDocument]] = []
        /// Every `stream` call (IO-01 export) with its batch size.
        public var streams: [StreamCall] = []
        /// The options of each `aggregate`, in the same order as `aggregates`.
        public var aggregateOptions: [AggregateOptions] = []
        public var explains: [ExplainTarget] = []
        /// The time limit of each `explain`, in the same order as `explains`.
        public var explainTimeLimits: [Int32] = []
        public var listIndexes = 0
        /// The time limit of each `listIndexes`.
        public var listIndexesTimeLimits: [Int32] = []
        public var indexWrites: [IndexCall] = []
        /// The time limit of each index change, in the same order as `indexWrites`.
        public var indexWriteTimeLimits: [Int32] = []
        public var close = 0
    }

    /// One write, as the fake saw it.
    public enum WriteCall: Sendable, Equatable {
        case insert(Int)
        case update(BSONDocument, BSONDocument)
        /// An update pipeline (`u: [ … ]`): the filter and the stages.
        case pipelineUpdate(BSONDocument, [BSONDocument])
        case replace(BSONDocument)
        case delete(BSONDocument, multi: Bool)
    }

    /// One `stream` call.
    public struct StreamCall: Sendable, Equatable {
        public var target: ExplainTarget
        public var namespace: MongoNamespace
        public var batchSize: Int
    }

    /// One index change, as the fake saw it.
    public enum IndexCall: Sendable, Equatable {
        case create(keys: BSONDocument, options: BSONDocument)
        case drop(String)
        case setHidden(String, Bool)
    }

    /// One `sample` call.
    public struct SampleCall: Sendable, Equatable {
        public var size: Int
        public var namespace: MongoNamespace

        public init(size: Int, namespace: MongoNamespace) {
            self.size = size
            self.namespace = namespace
        }
    }

    private struct State {
        var calls = Calls()
        var connectError: (any Error)?
        var listCollectionsError: (any Error)?
        var listDatabasesError: (any Error)?
        var gate: CheckedContinuation<Void, Never>?
        var holdConnect = false
        var findError: (any Error)?
        var countError: (any Error)?
        var sampleError: (any Error)?
        var writeError: (any Error)?
        /// Thrown once by the next insert after it was applied: a failure whose outcome the client can't know (a
        /// time limit or a lost connection after the server wrote).
        var insertAppliedThenError: (any Error)?
        var aggregateError: (any Error)?
        var explainError: (any Error)?
        var explainResult: BSONDocument?
        var explainGate: CheckedContinuation<Void, Never>?
        var holdExplain = false
        var listIndexesError: (any Error)?
        var countGate: CheckedContinuation<Void, Never>?
        var holdCount = false
        var findGate: CheckedContinuation<Void, Never>?
        var holdFind = false
        var streamGate: CheckedContinuation<Void, Never>?
        var holdStreamAfter: Int?
        var streamFailure: (after: Int, error: any Error)?
        var aggregateGate: CheckedContinuation<Void, Never>?
        var holdAggregate = false
        var insertGate: CheckedContinuation<Void, Never>?
        var holdInsert = false
        var insertReleased = false
        var listDatabasesGate: CheckedContinuation<Void, Never>?
        var holdListDatabases = false
        var listCollectionsGate: CheckedContinuation<Void, Never>?
        var holdListCollections = false
        var catalog: InMemoryDatabaseConnector.Catalog
        var documents: [MongoNamespace: [BSONDocument]]
        var isReachable = true
        var reachabilityWatchers: [UUID: AsyncStream<Bool>.Continuation] = [:]
    }

    private let state: Mutex<State>

    public init(
        catalog: InMemoryDatabaseConnector.Catalog = InMemoryDatabaseConnector.sampleCatalog,
        documents: [MongoNamespace: [BSONDocument]] = SampleData.documents
    ) {
        state = Mutex(State(catalog: catalog, documents: documents))
    }

    /// What the clients' `serverReachability` streams report next, as a driver's monitors would.
    public func setServerReachable(_ isReachable: Bool) {
        let watchers = state.withLock { state -> [AsyncStream<Bool>.Continuation] in
            state.isReachable = isReachable
            return Array(state.reachabilityWatchers.values)
        }
        for watcher in watchers { watcher.yield(isReachable) }
    }

    public var isWatchingReachability: Bool { state.withLock { !$0.reachabilityWatchers.isEmpty } }

    public func failFind(with error: (any Error)?) { state.withLock { $0.findError = error } }
    public func failCount(with error: (any Error)?) { state.withLock { $0.countError = error } }
    public func failSample(with error: (any Error)?) { state.withLock { $0.sampleError = error } }
    public func failWrites(with error: (any Error)?) { state.withLock { $0.writeError = error } }
    /// Makes the next insert apply, then throw `error` (once), as a write whose reply was lost does.
    public func failNextInsertAfterApplying(with error: any Error) {
        state.withLock { $0.insertAppliedThenError = error }
    }
    public func failAggregate(with error: (any Error)?) { state.withLock { $0.aggregateError = error } }
    public func failExplain(with error: (any Error)?) { state.withLock { $0.explainError = error } }
    public func failListIndexes(with error: (any Error)?) { state.withLock { $0.listIndexesError = error } }
    /// Makes `explain` return this document instead of the in-memory client's synthetic COLLSCAN.
    public func setExplainResult(_ result: BSONDocument?) { state.withLock { $0.explainResult = result } }

    /// Makes the next `explain` suspend until `releaseExplain()` (or cancellation).
    public func holdNextExplain() { state.withLock { $0.holdExplain = true } }
    public var isHoldingExplain: Bool { state.withLock { $0.explainGate != nil } }
    public func releaseExplain() {
        let gate = state.withLock { state -> CheckedContinuation<Void, Never>? in
            defer { state.explainGate = nil }
            return state.explainGate
        }
        gate?.resume()
    }

    /// The current documents of a namespace (to assert on writes).
    public func documents(in namespace: MongoNamespace) -> [BSONDocument] {
        state.withLock { $0.documents[namespace] ?? [] }
    }

    fileprivate func takeInsertAppliedThenError() -> (any Error)? {
        state.withLock { state in
            defer { state.insertAppliedThenError = nil }
            return state.insertAppliedThenError
        }
    }

    fileprivate func throwIfWriteFails() throws {
        if let error = state.withLock({ $0.writeError }) { throw error }
    }

    fileprivate func inMemoryClient() -> InMemoryDatabaseConnector.Client {
        let (catalog, documents) = state.withLock { ($0.catalog, $0.documents) }
        return InMemoryDatabaseConnector.Client(catalog: catalog, store: InMemoryDatabaseConnector.Store(documents))
    }

    /// Indexes persist across calls, so they live in one store.
    fileprivate let indexStore = InMemoryDatabaseConnector.Store([:])
    fileprivate func indexClient() -> InMemoryDatabaseConnector.Client {
        InMemoryDatabaseConnector.Client(catalog: state.withLock { $0.catalog }, store: indexStore)
    }

    fileprivate func adopt(
        _ client: InMemoryDatabaseConnector.Client, namespace: MongoNamespace, call: WriteCall, maxTimeMS: Int32
    ) {
        let updated = client.documents[namespace] ?? []
        state.withLock {
            $0.documents[namespace] = updated
            $0.calls.writes.append(call)
            $0.calls.writeTimeLimits.append(maxTimeMS)
        }
    }

    fileprivate func recordIndexWrite(_ call: IndexCall, maxTimeMS: Int32) {
        state.withLock {
            $0.calls.indexWrites.append(call)
            $0.calls.indexWriteTimeLimits.append(maxTimeMS)
        }
    }

    /// Makes the next `count` suspend until `releaseCount()` (or cancellation).
    public func holdNextCount() { state.withLock { $0.holdCount = true } }
    public var isHoldingCount: Bool { state.withLock { $0.countGate != nil } }
    public func releaseCount() {
        let gate = state.withLock { state -> CheckedContinuation<Void, Never>? in
            defer { state.countGate = nil }
            return state.countGate
        }
        gate?.resume()
    }
    public func setDocuments(_ documents: [MongoNamespace: [BSONDocument]]) {
        state.withLock { $0.documents = documents }
    }

    /// Makes the next `stream` suspend after delivering `batches` batches, until `releaseStream()` or
    /// cancellation (which then ends the stream with `CancellationError`, like the live cursor).
    public func holdNextStream(afterBatches batches: Int) { state.withLock { $0.holdStreamAfter = batches } }
    public var isHoldingStream: Bool { state.withLock { $0.streamGate != nil } }
    public func releaseStream() {
        let gate = state.withLock { state -> CheckedContinuation<Void, Never>? in
            defer { state.streamGate = nil }
            return state.streamGate
        }
        gate?.resume()
    }

    /// Makes streams throw `error` after delivering `batches` batches (nil clears it).
    public func failStream(afterBatches batches: Int = 0, with error: (any Error)?) {
        state.withLock { $0.streamFailure = error.map { (batches, $0) } }
    }

    /// Makes the next `find` suspend until `releaseFind()`.
    public func holdNextFind() { state.withLock { $0.holdFind = true } }
    public var isHoldingFind: Bool { state.withLock { $0.findGate != nil } }
    public func releaseFind() {
        let gate = state.withLock { state -> CheckedContinuation<Void, Never>? in
            defer { state.findGate = nil }
            return state.findGate
        }
        gate?.resume()
    }

    /// Makes the next `aggregate` suspend until `releaseAggregate()` (or cancellation).
    public func holdNextAggregate() { state.withLock { $0.holdAggregate = true } }
    public var isHoldingAggregate: Bool { state.withLock { $0.aggregateGate != nil } }
    public func releaseAggregate() {
        let gate = state.withLock { state -> CheckedContinuation<Void, Never>? in
            defer { state.aggregateGate = nil }
            return state.aggregateGate
        }
        gate?.resume()
    }

    /// Makes the next `insert` suspend until `releaseInsert()`, whatever cancellation says: like a write already on
    /// the server, it's applied even when the run that sent it was cancelled meanwhile.
    public func holdNextInsert() {
        state.withLock {
            $0.holdInsert = true
            $0.insertReleased = false
        }
    }
    public var isHoldingInsert: Bool { state.withLock { $0.insertGate != nil } }
    /// Lets the held insert go on (or the next one, if it hasn't arrived yet).
    public func releaseInsert() {
        let gate = state.withLock { state -> CheckedContinuation<Void, Never>? in
            defer { state.insertGate = nil }
            if state.insertGate == nil { state.insertReleased = true }
            return state.insertGate
        }
        gate?.resume()
    }

    fileprivate func waitIfInsertHeld() async {
        let hold = state.withLock { state -> Bool in
            defer { state.holdInsert = false }
            return state.holdInsert && !state.insertReleased
        }
        guard hold else { return }
        await withCheckedContinuation { continuation in
            let released = state.withLock { state -> Bool in
                guard !state.insertReleased else { return true }
                state.insertGate = continuation
                return false
            }
            if released { continuation.resume() }
        }
    }

    public var calls: Calls { state.withLock { $0.calls } }

    public func failConnect(with error: (any Error)?) { state.withLock { $0.connectError = error } }
    public func failListDatabases(with error: (any Error)?) { state.withLock { $0.listDatabasesError = error } }
    public func failListCollections(with error: (any Error)?) { state.withLock { $0.listCollectionsError = error } }
    public func setCatalog(_ catalog: InMemoryDatabaseConnector.Catalog) { state.withLock { $0.catalog = catalog } }

    /// Makes the next `listCollections` suspend until `releaseListCollections()`; a failure or catalog set meanwhile
    /// applies to it. Like the live driver, a call whose task is cancelled meanwhile ends with `CancellationError`.
    public func holdNextListCollections() { state.withLock { $0.holdListCollections = true } }
    public var isHoldingListCollections: Bool { state.withLock { $0.listCollectionsGate != nil } }
    public func releaseListCollections() {
        let gate = state.withLock { state -> CheckedContinuation<Void, Never>? in
            defer { state.listCollectionsGate = nil }
            return state.listCollectionsGate
        }
        gate?.resume()
    }

    /// Makes the next `listDatabases` suspend until `releaseListDatabases()`; a failure set meanwhile applies to it.
    public func holdNextListDatabases() { state.withLock { $0.holdListDatabases = true } }
    public var isHoldingListDatabases: Bool { state.withLock { $0.listDatabasesGate != nil } }
    public func releaseListDatabases() {
        let gate = state.withLock { state -> CheckedContinuation<Void, Never>? in
            defer { state.listDatabasesGate = nil }
            return state.listDatabasesGate
        }
        gate?.resume()
    }

    /// Makes the next `connect` suspend until `releaseConnect()`.
    public func holdNextConnect() { state.withLock { $0.holdConnect = true } }

    public var isHoldingConnect: Bool { state.withLock { $0.gate != nil } }

    public func releaseConnect() {
        let gate = state.withLock { state -> CheckedContinuation<Void, Never>? in
            defer { state.gate = nil }
            return state.gate
        }
        gate?.resume()
    }

    public func connect(to profile: ConnectionProfile) async throws -> any DatabaseClient {
        let hold = state.withLock { state -> Bool in
            state.calls.connect += 1
            state.calls.connectedURIs.append(profile.uri)
            defer { state.holdConnect = false }
            return state.holdConnect
        }
        if hold {
            await withCheckedContinuation { continuation in state.withLock { $0.gate = continuation } }
        }
        if let error = state.withLock({ $0.connectError }) { throw error }
        return Client(owner: self)
    }

    struct Client: DatabaseClient {
        let owner: ScriptedDatabaseConnector

        func listDatabases() async throws -> [DatabaseInfo] {
            let hold = owner.state.withLock { state -> Bool in
                state.calls.listDatabases += 1
                defer { state.holdListDatabases = false }
                return state.holdListDatabases
            }
            if hold {
                await withCheckedContinuation { continuation in
                    owner.state.withLock { $0.listDatabasesGate = continuation }
                }
            }
            let (error, catalog) = owner.state.withLock { ($0.listDatabasesError, $0.catalog) }
            if let error { throw error }
            return catalog.keys.sorted().map { DatabaseInfo(name: $0) }
        }

        func listCollections(in database: String, maxTimeMS: Int32) async throws -> [CollectionInfo] {
            let hold = owner.state.withLock { state -> Bool in
                state.calls.listCollections.append(database)
                state.calls.listCollectionsTimeLimits.append(maxTimeMS)
                defer { state.holdListCollections = false }
                return state.holdListCollections
            }
            if hold {
                // The live worker checks for cancellation right before sending, so a call that waited its turn and was
                // cancelled meanwhile never runs.
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        // Checked under the lock so a cancel that races ahead of the gate still ends the wait.
                        owner.state.withLock { state in
                            if Task.isCancelled {
                                continuation.resume()
                            } else {
                                state.listCollectionsGate = continuation
                            }
                        }
                    }
                } onCancel: {
                    owner.releaseListCollections()
                }
                try Task.checkCancellation()
            }
            let (error, collections) = owner.state.withLock { ($0.listCollectionsError, $0.catalog[database] ?? []) }
            if let error { throw error }
            return collections
        }

        func find(_ query: FindQuery, in namespace: MongoNamespace) async throws -> DocumentPage {
            let hold = owner.state.withLock { state -> Bool in
                state.calls.finds.append(query)
                defer { state.holdFind = false }
                return state.holdFind
            }
            if hold {
                // Like the live driver: cancelling the task ends the held query with CancellationError.
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in owner.state.withLock { $0.findGate = continuation }
                    }
                } onCancel: {
                    owner.releaseFind()
                }
                try Task.checkCancellation()
            }
            let (error, documents, catalog) = owner.state.withLock { ($0.findError, $0.documents, $0.catalog) }
            if let error { throw error }
            return try await InMemoryDatabaseConnector(catalog: catalog, documents: documents)
                .connect(to: ConnectionProfile(name: "", uri: "mongodb://scripted"))
                .find(query, in: namespace)
        }

        func estimatedCount(of namespace: MongoNamespace, maxTimeMS: Int32) async throws -> Int64 {
            Int64(
                owner.state.withLock {
                    $0.calls.estimateTimeLimits.append(maxTimeMS)
                    return $0.documents[namespace]?.count ?? 0
                })
        }

        func count(_ filter: BSONDocument, in namespace: MongoNamespace, collation: BSONDocument?, maxTimeMS: Int32)
            async throws -> Int64
        {
            let hold = owner.state.withLock { state -> Bool in
                state.calls.counts.append(filter)
                state.calls.countCollations.append(collation)
                defer { state.holdCount = false }
                return state.holdCount
            }
            if hold {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in owner.state.withLock { $0.countGate = continuation }
                    }
                } onCancel: {
                    owner.releaseCount()
                }
                try Task.checkCancellation()
            }
            let (error, documents, catalog) = owner.state.withLock { ($0.countError, $0.documents, $0.catalog) }
            if let error { throw error }
            return try await InMemoryDatabaseConnector(catalog: catalog, documents: documents)
                .connect(to: ConnectionProfile(name: "", uri: "mongodb://scripted"))
                .count(filter, in: namespace, collation: collation, maxTimeMS: maxTimeMS)
        }

        /// Records the call and returns the first `size` documents (deterministic, like the in-memory client).
        func sample(_ size: Int, in namespace: MongoNamespace) async throws -> [BSONDocument] {
            let (error, documents) = owner.state.withLock { state in
                state.calls.samples.append(SampleCall(size: size, namespace: namespace))
                return (state.sampleError, state.documents[namespace] ?? [])
            }
            if let error { throw error }
            return Array(documents.prefix(max(size, 0)))
        }

        // Writes go to the scripted document store, so later finds see them.

        func insert(_ documents: [BSONDocument], into namespace: MongoNamespace, maxTimeMS: Int32) async throws
            -> [BSONValue]
        {
            await owner.waitIfInsertHeld()
            try owner.throwIfWriteFails()
            let client = owner.inMemoryClient()
            let ids = try await client.insert(documents, into: namespace, maxTimeMS: maxTimeMS)
            owner.adopt(client, namespace: namespace, call: .insert(documents.count), maxTimeMS: maxTimeMS)
            if let lost = owner.takeInsertAppliedThenError() { throw lost }
            return ids
        }

        func update(
            _ filter: BSONDocument, with update: BSONDocument, in namespace: MongoNamespace, multi: Bool,
            maxTimeMS: Int32
        ) async throws -> WriteResult {
            try owner.throwIfWriteFails()
            let client = owner.inMemoryClient()
            let result = try await client.update(
                filter, with: update, in: namespace, multi: multi, maxTimeMS: maxTimeMS)
            owner.adopt(client, namespace: namespace, call: .update(filter, update), maxTimeMS: maxTimeMS)
            return result
        }

        func update(
            _ filter: BSONDocument, pipeline: [BSONDocument], in namespace: MongoNamespace, maxTimeMS: Int32
        ) async throws -> WriteResult {
            try owner.throwIfWriteFails()
            let client = owner.inMemoryClient()
            let result = try await client.update(filter, pipeline: pipeline, in: namespace, maxTimeMS: maxTimeMS)
            owner.adopt(client, namespace: namespace, call: .pipelineUpdate(filter, pipeline), maxTimeMS: maxTimeMS)
            return result
        }

        func replace(
            _ filter: BSONDocument, with replacement: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32
        ) async throws -> WriteResult {
            try owner.throwIfWriteFails()
            let client = owner.inMemoryClient()
            let result = try await client.replace(filter, with: replacement, in: namespace, maxTimeMS: maxTimeMS)
            owner.adopt(client, namespace: namespace, call: .replace(filter), maxTimeMS: maxTimeMS)
            return result
        }

        func delete(_ filter: BSONDocument, in namespace: MongoNamespace, multi: Bool, maxTimeMS: Int32) async throws
            -> Int64
        {
            try owner.throwIfWriteFails()
            let client = owner.inMemoryClient()
            let deleted = try await client.delete(filter, in: namespace, multi: multi, maxTimeMS: maxTimeMS)
            owner.adopt(client, namespace: namespace, call: .delete(filter, multi: multi), maxTimeMS: maxTimeMS)
            return deleted
        }

        func aggregate(_ pipeline: [BSONDocument], in namespace: MongoNamespace, options: AggregateOptions)
            async throws -> [BSONDocument]
        {
            let hold = owner.state.withLock { state -> Bool in
                state.calls.aggregates.append(pipeline)
                state.calls.aggregateOptions.append(options)
                defer { state.holdAggregate = false }
                return state.holdAggregate
            }
            if hold {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        owner.state.withLock { $0.aggregateGate = continuation }
                    }
                } onCancel: {
                    owner.releaseAggregate()
                }
                try Task.checkCancellation()
            }
            if let error = owner.state.withLock({ $0.aggregateError }) { throw error }
            return try await owner.inMemoryClient().aggregate(pipeline, in: namespace, options: options)
        }

        func listIndexes(in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> [IndexInfo] {
            let error = owner.state.withLock { state in
                state.calls.listIndexes += 1
                state.calls.listIndexesTimeLimits.append(maxTimeMS)
                return state.listIndexesError
            }
            if let error { throw error }
            return try await owner.indexClient().listIndexes(in: namespace, maxTimeMS: maxTimeMS)
        }

        func createIndex(keys: BSONDocument, options: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32)
            async throws -> String
        {
            try owner.throwIfWriteFails()
            owner.recordIndexWrite(.create(keys: keys, options: options), maxTimeMS: maxTimeMS)
            return try await owner.indexClient().createIndex(
                keys: keys, options: options, in: namespace, maxTimeMS: maxTimeMS)
        }

        func dropIndex(named name: String, in namespace: MongoNamespace, maxTimeMS: Int32) async throws {
            try owner.throwIfWriteFails()
            owner.recordIndexWrite(.drop(name), maxTimeMS: maxTimeMS)
            try await owner.indexClient().dropIndex(named: name, in: namespace, maxTimeMS: maxTimeMS)
        }

        func setIndexHidden(_ hidden: Bool, named name: String, in namespace: MongoNamespace, maxTimeMS: Int32)
            async throws
        {
            try owner.throwIfWriteFails()
            owner.recordIndexWrite(.setHidden(name, hidden), maxTimeMS: maxTimeMS)
            try await owner.indexClient().setIndexHidden(hidden, named: name, in: namespace, maxTimeMS: maxTimeMS)
        }

        func explain(_ target: ExplainTarget, in namespace: MongoNamespace, maxTimeMS: Int32) async throws
            -> BSONDocument
        {
            let hold = owner.state.withLock { state -> Bool in
                state.calls.explains.append(target)
                state.calls.explainTimeLimits.append(maxTimeMS)
                defer { state.holdExplain = false }
                return state.holdExplain
            }
            if hold {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        owner.state.withLock { $0.explainGate = continuation }
                    }
                } onCancel: {
                    owner.releaseExplain()
                }
                try Task.checkCancellation()
            }
            let (error, result) = owner.state.withLock { ($0.explainError, $0.explainResult) }
            if let error { throw error }
            if let result { return result }
            return try await owner.inMemoryClient().explain(target, in: namespace, maxTimeMS: maxTimeMS)
        }

        func stream(
            _ target: ExplainTarget, in namespace: MongoNamespace, batchSize: Int,
            _ body: ([BSONDocument]) async throws -> Void
        ) async throws -> Int {
            let (hold, failure) = owner.state.withLock { state in
                state.calls.streams.append(StreamCall(target: target, namespace: namespace, batchSize: batchSize))
                defer { state.holdStreamAfter = nil }
                return (state.holdStreamAfter, state.streamFailure)
            }
            var delivered = 0
            func checkpoint() async throws {
                if let failure, delivered == failure.after { throw failure.error }
                if let hold, delivered == hold {
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { continuation in
                            // Checked under the lock so a cancel that races ahead of the gate still ends the wait.
                            owner.state.withLock { state in
                                if Task.isCancelled { continuation.resume() } else { state.streamGate = continuation }
                            }
                        }
                    } onCancel: {
                        owner.releaseStream()
                    }
                    try Task.checkCancellation()
                }
            }
            try await checkpoint()
            return try await owner.inMemoryClient().stream(target, in: namespace, batchSize: batchSize) { batch in
                try await body(batch)
                delivered += 1
                try await checkpoint()
            }
        }

        func close() async { owner.state.withLock { $0.calls.close += 1 } }

        func serverReachability() -> AsyncStream<Bool> {
            AsyncStream { continuation in
                let id = UUID()
                let current = owner.state.withLock { state -> Bool in
                    state.reachabilityWatchers[id] = continuation
                    return state.isReachable
                }
                continuation.yield(current)
                continuation.onTermination = { [owner] _ in
                    _ = owner.state.withLock { $0.reachabilityWatchers.removeValue(forKey: id) }
                }
            }
        }
    }
}
