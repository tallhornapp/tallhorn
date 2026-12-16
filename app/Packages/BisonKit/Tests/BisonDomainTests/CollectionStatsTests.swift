import BSONCore
import BisonDomain
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Synchronization
import Testing

@Test("listCollections entries parse name, type and every option the overview shows", .spec("UI-08"))
func parsesListCollectionsEntries() throws {
    let entry: BSONDocument = [
        "name": "events", "type": "collection",
        "options": [
            "capped": true, "size": .int64(1_048_576), "max": .int32(500), "clusteredIndex": ["key": ["_id": 1]],
            "validator": ["$jsonSchema": ["bsonType": "object"]], "validationLevel": "moderate",
            "collation": ["locale": "de"], "expireAfterSeconds": .int32(3_600),
            "changeStreamPreAndPostImages": ["enabled": true],
            "encryptedFields": ["fields": .array(BSONDocument(array: []))],
        ],
        "info": ["readOnly": true],
    ]
    let info = try #require(CollectionInfo(listCollectionsEntry: entry))
    #expect(info.name == "events" && info.kind == .collection)
    let properties = info.properties
    #expect(properties.isCapped && properties.cappedSize == 1_048_576 && properties.cappedMax == 500)
    #expect(properties.isClustered && properties.hasValidator && properties.validationLevel == "moderate")
    #expect(properties.collationLocale == "de" && properties.expireAfterSeconds == 3_600)
    #expect(properties.recordsChangeStreamImages && properties.isEncrypted && properties.isReadOnly)
    #expect(
        properties.badges.map(\.title) == [
            "Capped", "Clustered", "TTL", "Validation", "Encrypted", "Collation: de", "Pre/Post Images", "Read-Only",
        ])
}

@Test("views and time-series collections carry their source and time field", .spec("UI-08"))
func parsesViewsAndTimeSeries() throws {
    let view = try #require(
        CollectionInfo(
            listCollectionsEntry: [
                "name": "v", "type": "view",
                "options": ["viewOn": "orders", "pipeline": .array(BSONDocument(array: []))],
            ]
        ))
    #expect(view.kind == .view && view.properties.badges == [.view(on: "orders")])
    let series = try #require(
        CollectionInfo(
            listCollectionsEntry: ["name": "m", "type": "timeseries", "options": ["timeseries": ["timeField": "ts"]]]))
    #expect(series.kind == .timeseries && series.properties.badges == [.timeseries(timeField: "ts")])
    #expect(CollectionInfo(listCollectionsEntry: ["type": "collection"]) == nil)
    let plain = try #require(CollectionInfo(listCollectionsEntry: ["name": "p"]))
    #expect(plain == CollectionInfo(name: "p") && plain.properties.badges.isEmpty)
}

@Test("defaults don't count as properties: simple collation, off validation, empty validator, no max", .spec("UI-08"))
func ignoresDefaults() throws {
    let properties = CollectionProperties(
        listCollectionsEntry: [
            "name": "p",
            "options": [
                "capped": true, "size": .double(4_096), "max": .int32(0), "collation": ["locale": "simple"],
                "validator": ["a": 1], "validationLevel": "off", "clusteredIndex": false,
            ],
        ])
    #expect(properties.cappedSize == 4_096 && properties.cappedMax == nil)
    #expect(properties.collationLocale == nil && !properties.hasValidator && !properties.isClustered)
    #expect(CollectionProperties(listCollectionsEntry: ["options": ["validator": [:]]]).hasValidator == false)
}

@Test("every badge explains itself", .spec("UI-08"))
func badgeDetails() {
    let badges: [CollectionBadge] = [
        .view(on: "orders"), .timeseries(timeField: "ts"), .timeseries(timeField: nil),
        .capped(size: 2_000, max: 10), .capped(size: 2_000, max: nil), .capped(size: nil, max: nil), .clustered,
        .expires(afterSeconds: 60), .validated(level: "strict"), .encrypted, .collation(locale: "fr"),
        .changeStreamImages, .readOnly, .sharded(shards: 3),
    ]
    for badge in badges {
        #expect(!badge.title.isEmpty)
        #expect(!badge.detail.isEmpty)
    }
    #expect(CollectionBadge.view(on: "orders").detail.contains("orders"))
    #expect(CollectionBadge.capped(size: 2_000, max: 10).detail.contains("10 documents"))
    #expect(CollectionBadge.sharded(shards: 3).title == "Sharded")
}

@Test("$collStats results sum across shards; the index count is per shard", .spec("UI-08"))
func sumsShards() {
    let stats = CollectionStats(collStatsResults: [
        [
            "shard": "a", "count": .int32(10), "size": .int64(1_000), "storageSize": .int32(4_096),
            "freeStorageSize": .int32(0), "nindexes": .int32(2), "totalIndexSize": .int32(8_192),
        ],
        [
            "shard": "b", "count": .int64(30), "size": .double(3_000), "storageSize": .int32(8_192),
            "freeStorageSize": .int32(512), "nindexes": .int32(2), "totalIndexSize": .int32(8_192),
        ],
    ])
    #expect(stats.count == 40 && stats.dataSize == 4_000 && stats.storageSize == 12_288)
    #expect(stats.freeStorageSize == 512 && stats.indexCount == 2 && stats.indexSize == 16_384)
    #expect(stats.shards == 2 && stats.averageDocumentSize == 100)
}

@Test("missing numbers stay unknown rather than zero", .spec("UI-08"))
func missingNumbers() {
    let stats = CollectionStats(collStatsResults: [["count": .int32(0), "size": .int32(0)]])
    #expect(stats.count == 0 && stats.dataSize == 0)
    #expect(stats.storageSize == nil && stats.indexCount == nil && stats.freeStorageSize == nil)
    #expect(stats.averageDocumentSize == nil)
    #expect(CollectionStats(collStatsResults: []).shards == 1)
}

@Test("dbStats parses totals and hides the volume on sharded clusters", .spec("UI-08"))
func parsesDatabaseStats() throws {
    let reply: BSONDocument = [
        "db": "shop", "collections": .int32(4), "views": .int32(1), "objects": .int64(1_200), "dataSize": .double(9e5),
        "storageSize": .int32(40_960), "indexes": .int32(6), "indexSize": .int32(20_480),
        "fsUsedSize": .int64(100_000_000), "fsTotalSize": .int64(500_000_000), "ok": .double(1),
    ]
    let stats = DatabaseStats(dbStatsReply: reply)
    #expect(stats.collections == 4 && stats.views == 1 && stats.objects == 1_200 && stats.dataSize == 900_000)
    #expect(stats.storageSize == 40_960 && stats.indexes == 6 && stats.indexSize == 20_480)
    #expect(stats.filesystemUsed == 100_000_000 && stats.filesystemTotal == 500_000_000)

    let sharded = try BSONDocument(reply.map { ($0.key, $0.value) } + [("raw", .document(["s0/host:1": ["ok": 1]]))])
    let shardedStats = DatabaseStats(dbStatsReply: sharded)
    #expect(shardedStats.filesystemUsed == nil && shardedStats.filesystemTotal == nil && shardedStats.objects == 1_200)
}

@Test("the default collectionStats runs $collStats through aggregate; the default databaseStats is empty")
func defaultStatsImplementations() async throws {
    let client = AggregateOnlyClient(results: [["count": .int32(3), "size": .int32(300), "nindexes": .int32(1)]])
    let namespace = MongoNamespace(database: "d", collection: "c")
    let stats = try await client.collectionStats(of: namespace, maxTimeMS: 1_000)
    #expect(stats.count == 3 && stats.dataSize == 300 && stats.indexCount == 1)
    #expect(client.recorder.calls.withLock { $0 } == [CollectionStats.pipeline])
    #expect(try await client.databaseStats("d", maxTimeMS: 1_000) == DatabaseStats())
}

@Test("the demo engine reports sizes from its documents and refuses views", .spec("UI-08"))
func inMemoryStats() async throws {
    let client = try await InMemoryDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let users = try await client.collectionStats(
        of: MongoNamespace(database: "qa_shop", collection: "users"), maxTimeMS: 1_000)
    #expect((users.count ?? 0) > 0 && (users.dataSize ?? 0) > 0)
    #expect(users.storageSize.map { $0 % 4_096 == 0 } == true)
    #expect(users.indexCount == 1 && users.indexSize == 4_096)
    await #expect(throws: Problem.self) {
        _ = try await client.collectionStats(
            of: MongoNamespace(database: "qa_shop", collection: "paid_orders"), maxTimeMS: 1_000)
    }
    await #expect(throws: Problem.self) {
        _ = try await client.collectionStats(
            of: MongoNamespace(database: "qa_shop", collection: "missing"), maxTimeMS: 1_000)
    }
    let totals = try await client.databaseStats("qa_shop", maxTimeMS: 1_000)
    #expect(totals.collections == 3 && totals.views == 1 && totals.indexes == 3)
    #expect((totals.objects ?? 0) >= (users.count ?? 0))

    let readOnly = ReadOnlyDatabaseClient(client)
    #expect(try await readOnly.databaseStats("qa_shop", maxTimeMS: 1_000) == totals)
    #expect(
        try await readOnly.collectionStats(
            of: MongoNamespace(database: "qa_shop", collection: "users"), maxTimeMS: 1_000) == users)
}

@Test("byte counts use file-style units")
func byteFormat() {
    // A real zero reads as a number ("0 bytes"), never "Zero KB".
    #expect(ByteFormat.string(0).hasPrefix("0") && !ByteFormat.string(0).contains("Zero"))
    #expect(ByteFormat.string(1_500_000).contains("MB"))
}

/// A client whose only working read is `aggregate`, to exercise the protocol's default implementations.
private struct AggregateOnlyClient: DatabaseClient {
    let results: [BSONDocument]
    let recorder = Recorder()

    func aggregate(_ pipeline: [BSONDocument], in namespace: MongoNamespace, options: AggregateOptions) async throws
        -> [BSONDocument]
    {
        recorder.calls.withLock { $0.append(pipeline) }
        return results
    }

    func listDatabases() async throws -> [DatabaseInfo] { [] }
    func listCollections(in database: String, maxTimeMS: Int32) async throws -> [CollectionInfo] { [] }
    func find(_ query: FindQuery, in namespace: MongoNamespace) async throws -> DocumentPage {
        DocumentPage(documents: [], skip: 0, hasMore: false)
    }
    func estimatedCount(of namespace: MongoNamespace, maxTimeMS: Int32) async throws -> Int64 { 0 }
    func count(_ filter: BSONDocument, in namespace: MongoNamespace, collation: BSONDocument?, maxTimeMS: Int32)
        async throws -> Int64
    { 0 }
    func sample(_ size: Int, in namespace: MongoNamespace) async throws -> [BSONDocument] { [] }
    func insert(_ documents: [BSONDocument], into namespace: MongoNamespace, maxTimeMS: Int32) async throws
        -> [BSONValue]
    { [] }
    func update(
        _ filter: BSONDocument, with update: BSONDocument, in namespace: MongoNamespace, multi: Bool, maxTimeMS: Int32
    ) async throws -> WriteResult { WriteResult(matched: 0, modified: 0) }
    func replace(
        _ filter: BSONDocument, with replacement: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> WriteResult { WriteResult(matched: 0, modified: 0) }
    func update(
        _ filter: BSONDocument, pipeline: [BSONDocument], in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> WriteResult { WriteResult(matched: 0, modified: 0) }
    func delete(_ filter: BSONDocument, in namespace: MongoNamespace, multi: Bool, maxTimeMS: Int32) async throws
        -> Int64
    { 0 }
    func listIndexes(in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> [IndexInfo] { [] }
    func createIndex(keys: BSONDocument, options: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32)
        async throws -> String
    { "" }
    func dropIndex(named name: String, in namespace: MongoNamespace, maxTimeMS: Int32) async throws {}
    func setIndexHidden(_ hidden: Bool, named name: String, in namespace: MongoNamespace, maxTimeMS: Int32)
        async throws
    {}
    func explain(_ target: ExplainTarget, in namespace: MongoNamespace, maxTimeMS: Int32) async throws
        -> BSONDocument
    { [:] }
    func stream(
        _ target: ExplainTarget, in namespace: MongoNamespace, batchSize: Int,
        _ body: ([BSONDocument]) async throws -> Void
    ) async throws -> Int { 0 }
    func close() async {}
}

private final class Recorder: Sendable {
    let calls = Mutex<[[BSONDocument]]>([])
}
