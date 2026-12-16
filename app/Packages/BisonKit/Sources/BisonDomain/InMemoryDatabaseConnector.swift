import BSONCore
import Foundation
import SuiteCore
import Synchronization

/// A connector backed by a fixed in-memory catalog. Used by unit tests, SwiftUI previews and the
/// Debug-only demo mode (`BISON_SAMPLE_CATALOG=1`) until the live driver lands.
public struct InMemoryDatabaseConnector: DatabaseConnector {
    /// Database name → collections.
    public typealias Catalog = [String: [CollectionInfo]]

    private let catalog: Catalog
    private let store: Store
    private let failingHosts: Set<String>

    /// Documents shared by every client of this connector, so writes are visible to later reads.
    package final class Store: Sendable {
        let documents: Mutex<[MongoNamespace: [BSONDocument]]>
        let indexes = Mutex<[MongoNamespace: [IndexInfo]]>([:])
        package init(_ documents: [MongoNamespace: [BSONDocument]]) { self.documents = Mutex(documents) }
    }

    /// - Parameters:
    ///   - documents: contents per namespace (collections without an entry are empty).
    ///   - failingHosts: display hosts (see `ConnectionProfile.displayHost`) whose connection attempts fail.
    public init(
        catalog: Catalog = InMemoryDatabaseConnector.sampleCatalog,
        documents: [MongoNamespace: [BSONDocument]] = SampleData.documents,
        failingHosts: Set<String> = []
    ) {
        self.catalog = catalog
        self.store = Store(documents)
        self.failingHosts = failingHosts
    }

    public func connect(to profile: ConnectionProfile) async throws -> any DatabaseClient {
        if failingHosts.contains(profile.displayHost) {
            throw Problem(
                title: String(
                    localized: "inMemoryDatabaseConnector.cantReach", defaultValue: "Can't reach \(profile.displayHost)"
                ),
                message: String(
                    localized: "inMemoryDatabaseConnector.theServerDidntRespond",
                    defaultValue: "The server didn't respond."),
                recoverySuggestion: String(
                    localized: "inMemoryDatabaseConnector.checkTheHostName",
                    defaultValue: "Check the host name and that the server is running.")
            )
        }
        return Client(catalog: catalog, store: store)
    }

    /// Nothing in memory runs long enough for a time limit to matter: every `maxTimeMS` is accepted and unused.
    package struct Client: DatabaseClient {
        let catalog: Catalog
        let store: Store
        package var documents: [MongoNamespace: [BSONDocument]] { store.documents.withLock { $0 } }

        package init(catalog: Catalog, store: Store) {
            self.catalog = catalog
            self.store = store
        }

        package func listDatabases() async throws -> [DatabaseInfo] {
            catalog.keys.sorted().map { DatabaseInfo(name: $0, sizeOnDisk: Int64(catalog[$0]?.count ?? 0) * 4_096) }
        }

        package func listCollections(in database: String, maxTimeMS: Int32) async throws -> [CollectionInfo] {
            guard let collections = catalog[database] else {
                throw Problem(
                    title: String(
                        localized: "inMemoryDatabaseConnector.databaseNotFound", defaultValue: "Database not found"),
                    message: String(
                        localized: "inMemoryDatabaseConnector.doesntExistOnThis",
                        defaultValue: "“\(database)” doesn't exist on this server.")
                )
            }
            return collections.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }

        package func find(_ query: FindQuery, in namespace: MongoNamespace) async throws -> DocumentPage {
            let all = documents[namespace] ?? []
            let collation = InMemoryCollation(query.collation)
            var matching = all.filter { InMemoryQuery.matches($0, filter: query.filter, collation: collation) }
            if let sort = query.sort { matching = InMemoryQuery.sorted(matching, by: sort, collation: collation) }
            let window = matching.dropFirst(query.skip).prefix(query.limit + 1).map {
                InMemoryQuery.project($0, query.projection)
            }
            // Like the live driver, stop at the byte budget; the documents not read may still be there.
            let read = window.prefix(byteBudget: query.maxBytes)
            return DocumentPage(
                documents: Array(read.prefix(query.limit)), skip: query.skip,
                hasMore: read.count > query.limit || read.count < window.count)
        }

        package func estimatedCount(of namespace: MongoNamespace, maxTimeMS: Int32) async throws -> Int64 {
            Int64(documents[namespace]?.count ?? 0)
        }

        /// Deterministic stand-in for `$sample`: the first `size` documents.
        package func sample(_ size: Int, in namespace: MongoNamespace) async throws -> [BSONDocument] {
            Array((documents[namespace] ?? []).prefix(max(size, 0)))
        }

        package func count(
            _ filter: BSONDocument, in namespace: MongoNamespace, collation: BSONDocument?, maxTimeMS: Int32
        ) async throws -> Int64 {
            let collation = InMemoryCollation(collation)
            return Int64(
                (documents[namespace] ?? []).filter { InMemoryQuery.matches($0, filter: filter, collation: collation) }
                    .count)
        }

        package func insert(_ documents: [BSONDocument], into namespace: MongoNamespace, maxTimeMS: Int32)
            async throws -> [BSONValue]
        {
            let prepared = try documents.map { document -> BSONDocument in
                guard document["_id"] == nil else { return document }
                return try BSONDocument([("_id", .objectId(.generate()))] + document.map { ($0.key, $0.value) })
            }
            store.documents.withLock { $0[namespace, default: []].append(contentsOf: prepared) }
            return prepared.compactMap { $0["_id"] }
        }

        package func update(
            _ filter: BSONDocument, with update: BSONDocument, in namespace: MongoNamespace, multi: Bool,
            maxTimeMS: Int32
        ) async throws -> WriteResult {
            try WriteDocumentRules.checkUpdate(update)
            let change = InMemoryQuery.update(from: update)
            return store.documents.withLock { all in
                var matched: Int64 = 0
                var modified: Int64 = 0
                for (index, document) in (all[namespace] ?? []).enumerated()
                where InMemoryQuery.matches(document, filter: filter) {
                    matched += 1
                    let updated = DocumentDiff.apply(change, to: document)
                    if updated.bytes != document.bytes {
                        all[namespace]?[index] = updated
                        modified += 1
                    }
                    if !multi { break }
                }
                return WriteResult(matched: matched, modified: modified)
            }
        }

        package func update(
            _ filter: BSONDocument, pipeline: [BSONDocument], in namespace: MongoNamespace, maxTimeMS: Int32
        ) async throws -> WriteResult {
            try WriteDocumentRules.checkPipeline(pipeline)
            return try store.documents.withLock { all throws(Problem) in
                guard
                    let index = (all[namespace] ?? []).firstIndex(where: { InMemoryQuery.matches($0, filter: filter) }),
                    let original = all[namespace]?[index]
                else { return WriteResult(matched: 0, modified: 0) }
                let updated = try InMemoryExpression.applyUpdatePipeline(pipeline, to: original)
                guard updated.bytes != original.bytes else { return WriteResult(matched: 1, modified: 0) }
                all[namespace]?[index] = updated
                return WriteResult(matched: 1, modified: 1)
            }
        }

        package func replace(
            _ filter: BSONDocument, with replacement: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32
        ) async throws -> WriteResult {
            try WriteDocumentRules.checkReplacement(replacement)
            return store.documents.withLock { all in
                guard
                    let index = (all[namespace] ?? []).firstIndex(where: { InMemoryQuery.matches($0, filter: filter) })
                else { return WriteResult(matched: 0, modified: 0) }
                let original = all[namespace]?[index]
                var fields = replacement.filter { $0.key != "_id" }.map { ($0.key, $0.value) }
                if let id = original?["_id"] { fields.insert(("_id", id), at: 0) }
                let replaced = (try? BSONDocument(fields)) ?? replacement
                all[namespace]?[index] = replaced
                return WriteResult(matched: 1, modified: replaced.bytes == original?.bytes ? 0 : 1)
            }
        }

        package func delete(_ filter: BSONDocument, in namespace: MongoNamespace, multi: Bool, maxTimeMS: Int32)
            async throws -> Int64
        {
            store.documents.withLock { all in
                var remaining: [BSONDocument] = []
                var deleted: Int64 = 0
                for document in all[namespace] ?? [] {
                    if (multi || deleted == 0) && InMemoryQuery.matches(document, filter: filter) {
                        deleted += 1
                    } else {
                        remaining.append(document)
                    }
                }
                all[namespace] = remaining
                return deleted
            }
        }

        package func aggregate(
            _ pipeline: [BSONDocument], in namespace: MongoNamespace, options: AggregateOptions
        ) async throws -> [BSONDocument] {
            let results = InMemoryQuery.run(pipeline, on: documents[namespace] ?? [])
            return options.withinByteBudget(options.limit.map { Array(results.prefix($0)) } ?? results)
        }

        package func listIndexes(in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> [IndexInfo] {
            let created = store.indexes.withLock { $0[namespace] ?? [] }
            return [IndexInfo(name: "_id_", keys: ["_id": 1], sizeBytes: 4_096, usageCount: 0)] + created
        }

        package func createIndex(
            keys: BSONDocument, options: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32
        ) async throws -> String {
            let name: String =
                if case .string(let given) = options["name"] { given } else {
                    keys.map { "\($0.key)_\(ShellSyntax.render($0.value))" }.joined(separator: "_")
                }
            var info = IndexInfo(
                name: name, keys: keys, isUnique: options["unique"] == .bool(true),
                isSparse: options["sparse"] == .bool(true), isHidden: options["hidden"] == .bool(true),
                sizeBytes: 4_096, usageCount: 0)
            if case .document(let filter) = options["partialFilterExpression"] { info.partialFilter = filter }
            if case .int32(let seconds) = options["expireAfterSeconds"] { info.expireAfterSeconds = Int64(seconds) }
            store.indexes.withLock { $0[namespace, default: []].append(info) }
            return name
        }

        package func dropIndex(named name: String, in namespace: MongoNamespace, maxTimeMS: Int32) async throws {
            let dropped = store.indexes.withLock { all -> Bool in
                let before = all[namespace]?.count ?? 0
                all[namespace]?.removeAll { $0.name == name }
                return (all[namespace]?.count ?? 0) < before
            }
            if !dropped {
                throw Problem(
                    title: String(
                        localized: "inMemoryDatabaseConnector.indexNotFound", defaultValue: "Index not found"),
                    message: String(
                        localized: "inMemoryDatabaseConnector.doesntExist", defaultValue: "“\(name)” doesn't exist."))
            }
        }

        package func setIndexHidden(
            _ hidden: Bool, named name: String, in namespace: MongoNamespace, maxTimeMS: Int32
        ) async throws {
            store.indexes.withLock { all in
                guard let index = all[namespace]?.firstIndex(where: { $0.name == name }) else { return }
                all[namespace]?[index].isHidden = hidden
            }
        }

        /// A plausible `executionStats` explain: a collection scan over every document.
        package func explain(_ target: ExplainTarget, in namespace: MongoNamespace, maxTimeMS: Int32) async throws
            -> BSONDocument
        {
            let all = documents[namespace] ?? []
            let returned: Int
            switch target {
            case .find(let query): returned = all.filter { InMemoryQuery.matches($0, filter: query.filter) }.count
            case .aggregate(let pipeline, _): returned = InMemoryQuery.run(pipeline, on: all).count
            }
            let stage: BSONValue = ["stage": "COLLSCAN", "direction": "forward"]
            return [
                "queryPlanner": [
                    "namespace": .string(namespace.description), "winningPlan": stage,
                    "rejectedPlans": .array(BSONDocument(array: [])),
                ],
                "executionStats": [
                    "nReturned": .int32(Int32(returned)), "executionTimeMillis": 0, "totalKeysExamined": 0,
                    "totalDocsExamined": .int32(Int32(all.count)),
                ],
                "ok": 1.0,
            ]
        }

        package func stream(
            _ target: ExplainTarget, in namespace: MongoNamespace, batchSize: Int,
            _ body: ([BSONDocument]) async throws -> Void
        ) async throws -> Int {
            let results: [BSONDocument]
            switch target {
            case .find(let query):
                var page = try await find(
                    FindQuery(
                        filter: query.filter, projection: query.projection, sort: query.sort,
                        collation: query.collation, skip: query.skip, limit: Int.max - 1), in: namespace
                ).documents
                if query.limit > 0, query.limit < page.count { page = Array(page.prefix(query.limit)) }
                results = page
            case .aggregate(let pipeline, _):
                results = InMemoryQuery.run(pipeline, on: documents[namespace] ?? [])
            }
            for start in stride(from: 0, to: results.count, by: max(1, batchSize)) {
                try Task.checkCancellation()
                try await body(Array(results[start..<min(start + max(1, batchSize), results.count)]))
            }
            return results.count
        }

        /// Sizes derived from the stored documents, so the demo overview has believable numbers.
        package func collectionStats(of namespace: MongoNamespace, maxTimeMS: Int32) async throws -> CollectionStats {
            guard let info = catalog[namespace.database]?.first(where: { $0.name == namespace.collection }) else {
                throw Problem(
                    title: String(
                        localized: "inMemoryDatabaseConnector.collectionNotFound", defaultValue: "Collection not found"),
                    message: String(
                        localized: "inMemoryDatabaseConnector.doesntExistOnThis",
                        defaultValue: "“\(namespace.description)” doesn't exist on this server."))
            }
            guard info.kind != .view else {
                throw Problem(
                    title: String(
                        localized: "inMemoryDatabaseConnector.viewsHaveNoStorage",
                        defaultValue: "Views have no storage statistics"),
                    message: String(
                        localized: "inMemoryDatabaseConnector.isAView",
                        defaultValue: "“\(namespace.collection)” is a view."))
            }
            let stored = documents[namespace] ?? []
            let dataSize = Int64(stored.reduce(0) { $0 + $1.byteCount })
            let indexCount = Int64(try await listIndexes(in: namespace).count)
            return CollectionStats(
                count: Int64(stored.count), dataSize: dataSize, storageSize: Self.pages(dataSize / 2),
                freeStorageSize: 0, indexCount: indexCount, indexSize: indexCount * 4_096)
        }

        package func databaseStats(_ database: String, maxTimeMS: Int32) async throws -> DatabaseStats {
            let collections = try await listCollections(in: database)
            var totals = DatabaseStats(
                collections: Int64(collections.count { $0.kind != .view }),
                views: Int64(collections.count { $0.kind == .view }), objects: 0, dataSize: 0, storageSize: 0,
                indexes: 0, indexSize: 0)
            for collection in collections where collection.kind != .view {
                let stats = try await collectionStats(
                    of: MongoNamespace(database: database, collection: collection.name), maxTimeMS: maxTimeMS)
                totals.objects? += stats.count ?? 0
                totals.dataSize? += stats.dataSize ?? 0
                totals.storageSize? += stats.storageSize ?? 0
                totals.indexes? += stats.indexCount ?? 0
                totals.indexSize? += stats.indexSize ?? 0
            }
            return totals
        }

        /// Rounds up to whole 4 KiB pages, as a storage engine allocates.
        private static func pages(_ bytes: Int64) -> Int64 { (bytes + 4_095) / 4_096 * 4_096 }

        package func close() async {}
    }

    /// A small realistic catalog (mirrors the QA seed data).
    public static let sampleCatalog: Catalog = [
        "qa_shop": [
            CollectionInfo(name: "users"),
            CollectionInfo(name: "orders"),
            CollectionInfo(name: "paid_orders", kind: .view, properties: Self.properties(viewOn: "orders")),
            CollectionInfo(name: "metrics", kind: .timeseries, properties: Self.properties(timeField: "ts")),
        ],
        "qa_types": [CollectionInfo(name: "all_types")],
        "qa_empty": [],
    ]

    private static func properties(viewOn: String? = nil, timeField: String? = nil) -> CollectionProperties {
        var properties = CollectionProperties()
        properties.viewOn = viewOn
        properties.timeField = timeField
        return properties
    }

    /// The demo catalog (`BISON_SAMPLE_CATALOG=1`): the sample catalog plus a database with many collections, for
    /// trying lots of tabs and a long sidebar. Tests use `sampleCatalog`, so this never moves their fixtures.
    public static let demoCatalog: Catalog = sampleCatalog.merging(
        ["qa_many_tabs": SampleData.manyTabsCollections.map { CollectionInfo(name: $0) }]
    ) { current, _ in current }
}
