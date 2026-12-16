import BSONCore
import Foundation
import MongoCore
import MongoTestSupport
import SuiteCore
import SuiteTestSupport
import Testing

@testable import BisonDomain
@testable import BisonDriver

private struct FakeResolver: DNSResolver {
    var fails = false

    func srvRecords(for name: String) async throws -> [SRVRecord] {
        if fails { throw CancellationError() }
        return [SRVRecord(port: 27017, target: "a.cluster.example.com.")]
    }

    func txtRecords(for name: String) async throws -> [String] { [] }
}

private let fastFail: Int32 = 300

@Test("mongodb+srv URIs are resolved with the system resolver; DNS failures leave the URI to libmongoc")
func srvResolution() async throws {
    let srv = "mongodb+srv://cluster.example.com/app"
    let resolved = try? await LiveDatabaseConnector(resolver: FakeResolver()).resolvedURI(srv)
    #expect(resolved == "mongodb://a.cluster.example.com:27017/app?tls=true")
    #expect((try? await LiveDatabaseConnector(resolver: FakeResolver(fails: true)).resolvedURI(srv)) == srv)
    #expect((try? await LiveDatabaseConnector(resolver: FakeResolver()).resolvedURI("mongodb://h")) == "mongodb://h")
}

@Test("DNS records that break the seed-list safety rules stop the connection with a clear problem")
func srvRejectionsSurface() async {
    // The fake answers with a host under cluster.example.com; this URI's domain is elsewhere.
    let connector = LiveDatabaseConnector(resolver: FakeResolver())
    let error = await #expect(throws: Problem.self) {
        _ = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb+srv://c.other.org"))
    }
    #expect(error?.title == "The DNS records for c.other.org were rejected")
}

@Test("an invalid connection string becomes a clear problem", .spec("CONN-01"))
func invalidURI() async {
    let error = await #expect(throws: Problem.self) {
        _ = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "Bad", uri: "http://nope"))
    }
    #expect(error?.title == "The connection string isn't valid")
}

@Test("an unreachable server fails at connect time with a 'can't reach' problem", .spec("CONN-06"))
func unreachable() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("driver-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let bundle = directory.appendingPathComponent("TLS/ca.pem")
    let connector = LiveDatabaseConnector(trustBundleURL: bundle, serverSelectionTimeoutMS: fastFail)
    let error = await #expect(throws: Problem.self) {
        _ = try await connector.connect(to: ConnectionProfile(name: "Down", uri: "mongodb://127.0.0.1:1/?tls=true"))
    }
    #expect(error?.title == "Can't reach 127.0.0.1:1")
    #expect(FileManager.default.fileExists(atPath: bundle.path))  // TLS trust bundle exported on demand
}

// QA F-M2-3: every connect exported the trust bundle, and Test Connection's Connect step included a 500 ms close.
@Test("only a TLS connection exports the trust bundle; Test Connection's short-lived pools poll", .spec("CONN-05"))
func trustBundleOnlyForTLS() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let bundle = directory.appendingPathComponent("TLS/ca.pem")
    #expect(try await LiveDatabaseConnector.caFile(for: "mongodb://127.0.0.1:1", trustBundleURL: bundle) == nil)
    #expect(!FileManager.default.fileExists(atPath: bundle.path))
    let tls = "mongodb://127.0.0.1:1/?tls=true"
    #expect(try await LiveDatabaseConnector.caFile(for: tls, trustBundleURL: bundle) == bundle.path)
    #expect(try await LiveDatabaseConnector.caFile(for: tls, trustBundleURL: nil) == nil)
    let configuration = LiveDatabaseConnector.poolConfiguration(caFile: nil, timeoutMS: 5)
    #expect(configuration.serverMonitoring == .polling && configuration.serverSelectionTimeoutMS == 5)
    #expect(MongoPool.Configuration().serverMonitoring == .automatic)  // a connection's own pool streams
}

@Test("the TLS trust bundle is exported again for each connection, so trust changes apply without a relaunch")
func trustBundleFollowsTrustChanges() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let bundle = directory.appendingPathComponent("TLS/ca.pem")
    #expect(try LiveDatabaseConnector.trustBundlePath(bundle) == bundle.path)
    // A root added or marked Never Trust since: the next connection's export replaces the stale bundle.
    try Data("stale".utf8).write(to: bundle)
    _ = try LiveDatabaseConnector.trustBundlePath(bundle)
    #expect(try String(contentsOf: bundle, encoding: .utf8) == TLSTrustStore.pemBundle())
    #expect(try LiveDatabaseConnector.trustBundlePath(nil) == nil)
}

@Test("a trust bundle that can't be refreshed falls back to the last export instead of blocking the connection")
func trustBundleFallsBack() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString)")
    let folder = directory.appendingPathComponent("TLS")
    let bundle = folder.appendingPathComponent("ca.pem")
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try? FileManager.default.removeItem(at: directory)
    }
    _ = try LiveDatabaseConnector.trustBundlePath(bundle)
    try Data("last export".utf8).write(to: bundle)
    // The folder can't be written now, so the refreshed bundle can't replace the old one.
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
    #expect(try LiveDatabaseConnector.trustBundlePath(bundle) == bundle.path)
    #expect(try String(contentsOf: bundle, encoding: .utf8) == "last export")
    // With no earlier export to fall back on, the failure surfaces.
    #expect(throws: (any Error).self) {
        _ = try LiveDatabaseConnector.trustBundlePath(folder.appendingPathComponent("none.pem"))
    }
}

@Test("default index names never trap, whatever number a key pattern holds", .spec("IDX-02"))
func defaultIndexNames() {
    let cases: [(BSONDocument, String)] = [
        (["a": 1, "b": -1], "a_1_b_-1"), (["a": 1.0, "b": .double(-1)], "a_1_b_-1"),
        (["x": .int64(1), "t": "text"], "x_1_t_text"), (["x": .double(1.5)], "x_1.5"),
        (["x": .double(.infinity)], "x_Infinity"), (["x": .double(-.infinity)], "x_-Infinity"),
        (["x": .double(.nan)], "x_NaN"), (["x": .double(1e20)], "x_1e+20"), (["x": .double(-9.3e18)], "x_-9.3e+18"),
        (["x": .decimal128(Decimal128("1")!)], "x_1"), (["x": true], "x_true"),
    ]
    for (keys, name) in cases {
        #expect(LiveDatabaseClient.defaultIndexName(keys) == name)
    }
}

@Test("an acknowledged write reply still fails on a write error, or on a write-concern error", .spec("EDT-03"))
func writeReplyFailures() throws {
    #expect(LiveDatabaseClient.failure(inWriteReply: ["ok": 1, "n": 1]) == nil)
    let duplicate = try #require(
        LiveDatabaseClient.failure(inWriteReply: [
            "ok": 1, "n": 0,
            "writeErrors": .array(
                BSONDocument(array: [["index": 0, "code": 11000, "errmsg": "E11000 duplicate key error"]])),
        ]))
    #expect(duplicate.domain == .server && duplicate.code == 11000 && duplicate.message == "E11000 duplicate key error")
    let unconfirmed = try #require(
        LiveDatabaseClient.failure(inWriteReply: [
            "ok": 1, "n": 1,
            "writeConcernError": ["code": 100, "codeName": "UnsatisfiableWriteConcern", "errmsg": "Not enough nodes"],
        ]))
    #expect(unconfirmed.domain == .writeConcern && unconfirmed.code == 100 && unconfirmed.message == "Not enough nodes")
    #expect(unconfirmed.problem(host: "h").title == "The write wasn't confirmed")
    let bare = LiveDatabaseClient.failure(inWriteReply: ["writeErrors": .array(BSONDocument(array: [[:]]))])
    #expect(bare?.message == "Write failed" && bare?.code == 0)
}

@Test("inserts are split by count and by size, keeping their order", .spec("EDT-05"))
func insertBatches() {
    let small: BSONDocument = ["i": 1]
    let cost = small.byteCount + LiveDatabaseClient.insertElementOverhead
    let documents = (0..<7).map { ["i": .int32(Int32($0))] as BSONDocument }
    #expect(LiveDatabaseClient.insertBatches(documents, maxCount: 3).map(\.count) == [3, 3, 1])
    #expect(LiveDatabaseClient.insertBatches(documents, maxBytes: cost * 2).map(\.count) == [2, 2, 2, 1])
    #expect(LiveDatabaseClient.insertBatches(documents).map(\.count) == [7])
    #expect(LiveDatabaseClient.insertBatches(documents, maxCount: 3).flatMap { $0 } == documents)
    // A document bigger than the budget goes on its own; the server then says whether it fits.
    let big: BSONDocument = ["s": .string(String(repeating: "x", count: 100))]
    #expect(LiveDatabaseClient.insertBatches([small, big, small], maxBytes: cost * 2).map(\.count) == [1, 1, 1])
    #expect(LiveDatabaseClient.insertBatches([]).isEmpty)
}

@Test("numeric sizes decode from any BSON number type")
func integers() {
    #expect(LiveDatabaseClient.integer(.int32(4)) == 4)
    #expect(LiveDatabaseClient.integer(.int64(5)) == 5)
    #expect(LiveDatabaseClient.integer(.double(6)) == 6)
    #expect(LiveDatabaseClient.integer(.double(.nan)) == nil)
    #expect(LiveDatabaseClient.integer(.string("7")) == nil)
}

@Test("errors map to problems; cancellation passes through")
func errorMapping() {
    let server = MongoError(domain: .server, code: 13, message: "no")
    #expect((LiveDatabaseClient.problem(for: server, host: "h") as? Problem)?.title == "Not allowed")
    #expect(LiveDatabaseClient.problem(for: CancellationError(), host: "h") is CancellationError)
    #expect((LiveDatabaseClient.problem(for: CocoaError(.fileNoSuchFile), host: "h") as? Problem) != nil)
}

@Test("a refused statistics request becomes StatsNotAllowed; other errors map as usual", .spec("UI-08"))
func statsErrorMapping() {
    let refused = LiveDatabaseClient.statsError(for: MongoError(domain: .server, code: 13, message: "no"), host: "h")
    #expect((refused as? StatsNotAllowed)?.problem.title == "Not allowed")
    let other = LiveDatabaseClient.statsError(for: MongoError(domain: .server, code: 2, message: "bad"), host: "h")
    #expect((other as? Problem)?.title == "The server returned an error")
    #expect(LiveDatabaseClient.statsError(for: CancellationError(), host: "h") is CancellationError)
}

@Test("a catalog entry names a collection of its own database, a time series by its own name", .spec("UI-08"))
func catalogCollectionNames() {
    #expect(LiveDatabaseClient.collectionName("shop.items", in: "shop") == "items")
    #expect(LiveDatabaseClient.collectionName("shop.system.buckets.metrics", in: "shop") == "metrics")
    #expect(LiveDatabaseClient.collectionName("shop.a.b", in: "shop") == "a.b")
    #expect(LiveDatabaseClient.collectionName("shopx.items", in: "shop") == nil)
    #expect(LiveDatabaseClient.collectionName(.int32(1), in: "shop") == nil)
}

@Suite(.integrationOnly, .serialized)
struct LiveDatabaseClientIntegrationTests {
    // QA F-M20-1: a collection sharded but still on one shard got no Sharded badge.
    @Test(
        "the cluster's catalog names a database's sharded collections; a replica set has none", .spec("UI-08"),
        .timeLimit(.minutes(3)))
    func shardedCollections() async throws {
        let cluster = try await TestCluster.shared(.sharded)
        let client = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "s", uri: cluster.uri))
        let admin = try await MongoPool.open(uri: cluster.uri)
        let database = TestCluster.uniqueDatabaseName()
        _ = try await admin.interactive.runCommand(["create": "plain"], database: database)
        _ = try await admin.interactive.runCommand(
            ["shardCollection": .string("\(database).items"), "key": ["_id": "hashed"]], database: "admin")
        // A sharded time series is listed by its buckets; it's named as the user sees it (QA review D8).
        _ = try await admin.interactive.runCommand(
            [
                "shardCollection": .string("\(database).metrics"), "key": ["meta": 1],
                "timeseries": ["timeField": "at", "metaField": "meta"],
            ], database: "admin")
        #expect(try await client.shardedCollections(in: database, maxTimeMS: 10_000) == ["items", "metrics"])
        #expect(try await client.shardedCollections(in: database + "x", maxTimeMS: 10_000).isEmpty)
        _ = try await admin.interactive.runCommand(["dropDatabase": 1], database: database)
        await admin.close()
        await client.close()

        let replicaSet = try await LiveDatabaseConnector().connect(
            to: ConnectionProfile(name: "r", uri: try await TestCluster.shared().uri))
        #expect(try await replicaSet.shardedCollections(in: database, maxTimeMS: 10_000).isEmpty)
        await replicaSet.close()
    }

    // QA F-M18-2.
    @Test("a live connection reports its servers reachable, until it closes", .spec("CONN-06"), .timeLimit(.minutes(1)))
    func reachability() async throws {
        let client = try await LiveDatabaseConnector().connect(
            to: ConnectionProfile(name: "t", uri: try await TestCluster.shared().uri))
        var updates = client.serverReachability().makeAsyncIterator()
        #expect(await updates.next() == true)
        await client.close()
        #expect(await updates.next() == nil)
    }

    @Test("browse a real deployment: databases, collections, paged documents, counts", .spec("DOC-01"), .spec("DOC-04"))
    func browse() async throws {
        let cluster = try await TestCluster.shared()
        let client = try await LiveDatabaseConnector().connect(
            to: ConnectionProfile(name: "Test", uri: cluster.uri))
        let database = TestCluster.uniqueDatabaseName()
        let setup = try await MongoPool.open(uri: cluster.uri)
        let documents = (0..<7).map { index in
            BSONValue.document(["_id": .int32(Int32(index)), "name": .string("n\(index)"), "big": .int64(1 << 60)])
        }
        _ = try await setup.interactive.runCommand(
            ["insert": "people", "documents": .array(BSONDocument(array: documents))], database: database)
        _ = try await setup.interactive.runCommand(
            ["create": "people_view", "viewOn": "people", "pipeline": .array(BSONDocument(array: []))],
            database: database)

        #expect(try await client.listDatabases().contains { $0.name == database && ($0.sizeOnDisk ?? 0) > 0 })
        let collections = try await client.listCollections(in: database)
        #expect(collections.map(\.name) == ["people", "people_view"])
        #expect(collections.map(\.kind) == [.collection, .view])
        #expect(collections[1].properties.viewOn == "people")

        let namespace = MongoNamespace(database: database, collection: "people")
        let first = try await client.find(
            FindQuery(projection: ["name": 1], sort: ["_id": -1], limit: 3), in: namespace)
        #expect(first.documents.map { $0["_id"] } == [BSONValue.int32(6), .int32(5), .int32(4)])
        #expect(first.documents[0].keys == ["_id", "name"])
        #expect(first.hasMore)

        let last = try await client.find(FindQuery(sort: ["_id": 1], skip: 6, limit: 3), in: namespace)
        #expect(last.documents.map { $0["big"] } == [BSONValue.int64(1 << 60)])
        #expect(!last.hasMore && last.skip == 6)
        #expect(try await client.estimatedCount(of: namespace) == 7)

        let error = await #expect(throws: Problem.self) {
            _ = try await client.find(FindQuery(filter: ["$bogus": 1]), in: namespace)
        }
        #expect(error?.title == "The server returned an error")

        _ = try await setup.interactive.runCommand(["dropDatabase": 1], database: database)
        await setup.close()
        await client.close()
    }
}

@Suite(.integrationOnly, .serialized)
struct LiveOverviewIntegrationTests {
    @Test("collection options, $collStats and dbStats come back from a real server", .spec("UI-08"))
    func overview() async throws {
        let cluster = try await TestCluster.shared()
        let client = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "Test", uri: cluster.uri))
        let database = TestCluster.uniqueDatabaseName()
        let setup = try await MongoPool.open(uri: cluster.uri)
        _ = try await setup.interactive.runCommand(
            ["create": "log", "capped": true, "size": 65_536, "max": 100], database: database)
        _ = try await setup.interactive.runCommand(
            [
                "create": "people", "validator": ["name": ["$type": "string"]], "validationLevel": "moderate",
                "collation": ["locale": "fr"],
            ], database: database)
        let documents = (0..<20).map { BSONValue.document(["_id": .int32(Int32($0)), "name": .string("n\($0)")]) }
        _ = try await setup.interactive.runCommand(
            ["insert": "people", "documents": .array(BSONDocument(array: documents))], database: database)
        _ = try await setup.interactive.runCommand(
            [
                "createIndexes": "people",
                "indexes": .array(BSONDocument(array: [.document(["key": ["name": 1], "name": "name_1"])])),
            ], database: database)

        let collections = try await client.listCollections(in: database)
        let log = try #require(collections.first { $0.name == "log" })
        #expect(log.properties.isCapped && log.properties.cappedSize == 65_536 && log.properties.cappedMax == 100)
        let people = try #require(collections.first { $0.name == "people" })
        #expect(people.properties.hasValidator && people.properties.validationLevel == "moderate")
        #expect(people.properties.collationLocale == "fr")

        let stats = try await client.collectionStats(
            of: MongoNamespace(database: database, collection: "people"), maxTimeMS: 5_000)
        #expect(stats.count == 20)
        #expect((stats.dataSize ?? 0) > 0 && (stats.storageSize ?? 0) > 0)
        #expect(stats.indexCount == 2 && (stats.indexSize ?? 0) > 0)
        #expect(stats.averageDocumentSize == (stats.dataSize ?? 0) / 20)

        let totals = try await client.databaseStats(database, maxTimeMS: 5_000)
        #expect(totals.collections == 2 && totals.objects == 20 && totals.indexes == 3)

        await #expect(throws: Problem.self) {
            _ = try await client.databaseStats("", maxTimeMS: 5_000)
        }

        _ = try await setup.interactive.runCommand(["dropDatabase": 1], database: database)
        await setup.close()
        await client.close()
    }
}

@Suite(.integrationOnly, .serialized)
struct LiveQueryIntegrationTests {
    @Test(
        "collation, exact count, $sample and keyset paging work against a real server",
        .spec("DOC-04", "DOC-05", "SCH-01"))
    func queryFeatures() async throws {
        let cluster = try await TestCluster.shared()
        let client = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "Test", uri: cluster.uri))
        let database = TestCluster.uniqueDatabaseName()
        let namespace = MongoNamespace(database: database, collection: "names")
        let setup = try await MongoPool.open(uri: cluster.uri)
        let names = ["b", "B", "a", "A", "c"]
        let documents = names.enumerated().map { index, name in
            BSONValue.document(["_id": .int32(Int32(index)), "name": .string(name)])
        }
        _ = try await setup.command(
            ["insert": "names", "documents": .array(BSONDocument(array: documents))], database: database)

        // Case-insensitive collation (strength 2) makes "a" match "A" too.
        let matched = try await client.find(
            FindQuery(filter: ["name": "a"], collation: ["locale": "en", "strength": 2]), in: namespace)
        #expect(matched.documents.count == 2)
        #expect(try await client.count(["name": "b"], in: namespace, maxTimeMS: 5_000) == 1)
        #expect(try await client.count([:], in: namespace, maxTimeMS: 5_000) == 5)
        #expect(try await client.count(["name": "zzz"], in: namespace, maxTimeMS: 5_000) == 0)
        #expect(try await client.sample(3, in: namespace).count == 3)
        #expect(try await client.sample(0, in: namespace).isEmpty)

        let pageOne = try await client.find(FindQuery(sort: ["_id": 1], limit: 2), in: namespace)
        let lastID = try #require(pageOne.documents.last?["_id"])
        let pageTwo = try await client.find(
            FindQuery(
                filter: try BSONDocument([("_id", .document(try BSONDocument([("$gt", lastID)])))]),
                sort: ["_id": 1], limit: 2), in: namespace)
        #expect(pageTwo.documents.map { $0["_id"] } == [BSONValue.int32(2), .int32(3)])

        _ = try await setup.command(["dropDatabase": 1], database: database)
        await setup.close()
        await client.close()
    }
}

@Suite(.integrationOnly, .serialized)
struct LiveWriteIntegrationTests {
    @Test("insert, update, replace and delete against a real server; write errors surface", .spec("EDT-03", "EDT-05"))
    func writes() async throws {
        let cluster = try await TestCluster.shared()
        let client = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "Test", uri: cluster.uri))
        let namespace = MongoNamespace(database: TestCluster.uniqueDatabaseName(), collection: "w")
        let ids = try await client.insert(
            [["name": "Ann", "big": .int64(9_007_199_254_740_993)], ["_id": 7, "name": "Bob"]], into: namespace)
        #expect(ids.count == 2 && ids[1] == .int32(7))
        if case .objectId = ids[0] {} else { Issue.record("expected a generated ObjectId") }

        let duplicate = await #expect(throws: Problem.self) {
            _ = try await client.insert([["_id": 7]], into: namespace)
        }
        #expect(duplicate?.details?.contains("duplicate key") == true)

        #expect(
            try await client.update(
                ["_id": 7, "name": "Bob"], with: ["$set": ["name": "Rob"]], in: namespace, multi: false)
                == WriteResult(matched: 1, modified: 1))
        #expect(  // the conflict guard no longer matches
            try await client.update(
                ["_id": 7, "name": "Bob"], with: ["$set": ["name": "X"]], in: namespace, multi: false
            )
            .matched == 0)
        #expect(try await client.replace(["_id": 7], with: ["name": "Zed"], in: namespace).modified == 1)
        let zed = try await client.find(FindQuery(filter: ["_id": 7]), in: namespace).documents.first
        #expect(zed?.keys == ["_id", "name"] && zed?["name"] == .string("Zed"))
        let ann = try await client.find(FindQuery(filter: ["name": "Ann"]), in: namespace).documents.first
        #expect(ann?["big"] == .int64(9_007_199_254_740_993))
        #expect(try await client.delete([:], in: namespace, multi: false) == 1)
        #expect(try await client.delete([:], in: namespace, multi: true) == 1)

        let pool = try await MongoPool.open(uri: cluster.uri)
        _ = try await pool.command(["dropDatabase": 1], database: namespace.database)
        await pool.close()
        await client.close()
    }
}

@Suite(.integrationOnly, .serialized)
struct LiveAnalysisIntegrationTests {
    @Test(
        "aggregate, indexes (create/list/hide/drop), explain and streaming against a real server",
        .spec("AGG-04", "IDX-01", "IDX-02", "EXP-01", "IO-01"))
    func analysis() async throws {
        let cluster = try await TestCluster.shared()
        let client = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "Test", uri: cluster.uri))
        let namespace = MongoNamespace(database: TestCluster.uniqueDatabaseName(), collection: "orders")
        _ = try await client.insert(
            (0..<300).map { ["n": .int32(Int32($0)), "status": $0 % 3 == 0 ? "paid" : "new"] }, into: namespace)

        let grouped = try await client.aggregate(
            [["$group": ["_id": "$status", "count": ["$sum": 1]]], ["$sort": ["_id": 1]]], in: namespace,
            options: AggregateOptions(allowDiskUse: true))
        #expect(grouped.map { $0["count"] } == [.int32(200), .int32(100)])
        #expect(
            try await client.aggregate([["$match": [:]]], in: namespace, options: AggregateOptions(limit: 7)).count == 7
        )

        let name = try await client.createIndex(keys: ["status": 1, "n": -1], options: [:], in: namespace)
        #expect(name == "status_1_n_-1")
        _ = try await client.createIndex(keys: ["n": 1], options: ["name": "by_n", "unique": true], in: namespace)
        var indexes = try await client.listIndexes(in: namespace)
        #expect(indexes.map(\.name) == ["_id_", "status_1_n_-1", "by_n"])
        #expect(indexes[2].isUnique && (indexes[0].sizeBytes ?? 0) > 0)
        #expect(indexes[1].usageCount != nil)
        try await client.setIndexHidden(true, named: "by_n", in: namespace)
        indexes = try await client.listIndexes(in: namespace)
        #expect(indexes.first { $0.name == "by_n" }?.isHidden == true)

        let findPlan = try await client.explain(
            .find(FindQuery(filter: ["status": "paid"], sort: ["n": -1])), in: namespace)
        #expect(findPlan["executionStats"] != nil)
        let aggregatePlan = try await client.explain(.aggregate([["$match": ["status": "paid"]]]), in: namespace)
        #expect(aggregatePlan["ok"] != nil)

        try await client.dropIndex(named: "by_n", in: namespace)
        await #expect(throws: Problem.self) { try await client.dropIndex(named: "by_n", in: namespace) }

        var batches: [Int] = []
        let streamed = try await client.stream(
            .find(FindQuery(filter: ["status": "new"], limit: 0)), in: namespace, batchSize: 64
        ) {
            batches.append($0.count)
        }
        #expect(streamed == 200 && batches.first == 64)
        #expect(
            try await client.stream(.aggregate([["$match": ["status": "paid"]]]), in: namespace, batchSize: 500) { _ in
            } == 100)

        let pool = try await MongoPool.open(uri: cluster.uri)
        _ = try await pool.command(["dropDatabase": 1], database: namespace.database)
        await pool.close()
        await client.close()
    }
}

@Suite(.integrationOnly, .serialized)
struct QueryRunnerIntegrationTests {
    @Test("builder statements run on a real server: find, aggregate, count and distinct", .spec("QRY-09"))
    func builderStatements() async throws {
        let cluster = try await TestCluster.shared()
        let client = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "Test", uri: cluster.uri))
        let database = TestCluster.uniqueDatabaseName()
        let setup = try await MongoPool.open(uri: cluster.uri)
        let documents = (1...9).map { index in
            BSONValue.document([
                "_id": .int32(Int32(index)), "tags": .array(BSONDocument(array: ["a", index % 2 == 0 ? "b" : "c"])),
            ])
        }
        _ = try await setup.interactive.runCommand(
            ["insert": "things", "documents": .array(BSONDocument(array: documents))], database: database)
        let namespace = MongoNamespace(database: database, collection: "things")
        let runner = QueryRunner(pageSize: 4)

        let find = try QueryStatementParser.parse("db.things.find({ _id: { $gt: 2 } }).sort({ _id: -1 }).limit(5)")
        #expect(
            try await runner.run(find, in: namespace, client: client)
                == .documents(
                    documents.reversed().prefix(4).compactMap { if case .document(let d) = $0 { d } else { nil } },
                    hasMore: true))
        #expect(
            try await runner.run(.count(collection: nil, filter: ["tags": "b"]), in: namespace, client: client)
                == .count(4))
        #expect(
            try await runner.run(.distinct(collection: nil, field: "tags", filter: [:]), in: namespace, client: client)
                == .values(["a", "b", "c"], hasMore: false))
        let grouped = try QueryStatementParser.parse(
            "[{ $unwind: '$tags' }, { $group: { _id: '$tags', n: { $sum: 1 } } }, { $sort: { _id: 1 } }]")
        #expect(
            try await runner.run(grouped, in: namespace, client: client)
                == .documents([["_id": "a", "n": 9], ["_id": "b", "n": 4], ["_id": "c", "n": 5]], hasMore: false))

        _ = try await setup.interactive.runCommand(["dropDatabase": 1], database: database)
        await setup.close()
        await client.close()
    }
}

@Suite(.integrationOnly, .serialized)
struct ChartPipelineIntegrationTests {
    @Test("built widget pipelines run on a real server and agree with the demo engine", .spec("DSH-08"))
    func chartPipelines() async throws {
        let cluster = try await TestCluster.shared()
        let client = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "Test", uri: cluster.uri))
        let database = TestCluster.uniqueDatabaseName()
        let setup = try await MongoPool.open(uri: cluster.uri)
        var data: [String: [BSONDocument]] = [:]
        for name in ["orders", "users"] {
            let documents = SampleData.documents[MongoNamespace(database: "qa_shop", collection: name)] ?? []
            data[name] = documents
            _ = try await setup.interactive.runCommand(
                ["insert": .string(name), "documents": .array(BSONDocument(array: documents.map(BSONValue.document)))],
                database: database)
        }
        let now = Date(timeIntervalSince1970: 1_767_225_600 + 3 * 3_600)
        let queries: [(String, ChartQuery)] =
            [
                ("orders", ChartQuery(dimension: ChartDimension(field: "status"), sort: .categoryAscending)),
                (
                    "orders",
                    ChartQuery(
                        filters: [
                            ChartFilter(field: "status", condition: .oneOf(["'paid'", "'new'"])),
                            ChartFilter(field: "total", condition: .between(min: "10", max: nil)),
                            ChartFilter(field: "createdAt", condition: .last(1, .year)),
                        ],
                        dimension: ChartDimension(field: "status"),
                        measures: [
                            ChartMeasure(field: "total", aggregate: .sum),
                            ChartMeasure(field: "total", aggregate: .max),
                            ChartMeasure(field: "userEmail", aggregate: .countDistinct),
                        ], sort: .categoryAscending)
                ),
                (
                    "orders",
                    ChartQuery(dimension: ChartDimension(field: "items", array: .length), sort: .categoryAscending)
                ),
                (
                    "users",
                    ChartQuery(
                        dimension: ChartDimension(field: "profile.age", binning: .number(10)),
                        series: ChartDimension(field: "plan"), sort: .categoryAscending)
                ),
                (
                    "users",
                    ChartQuery(
                        dimension: ChartDimension(field: "profile.tags", array: .unwind), sort: .categoryAscending)
                ),
                ("users", ChartQuery(fields: ["email", "plan"], sort: .categoryAscending, limit: 5)),
                ("users", ChartQuery(measures: [ChartMeasure(field: "profile.age", aggregate: .mean)])),
            ]
            + [DatePeriod.year, .quarter, .month, .week, .day, .hour].map {
                (
                    "orders",
                    ChartQuery(
                        dimension: ChartDimension(field: "createdAt", binning: .period($0)), sort: .categoryAscending)
                )
            }
            + [DateCycle.monthOfYear, .dayOfWeek, .hourOfDay].map {
                (
                    "users",
                    ChartQuery(
                        dimension: ChartDimension(field: "createdAt", binning: .cyclic($0)), sort: .categoryAscending)
                )
            }
        let runner = QueryRunner(pageSize: 1_000)
        for (collection, query) in queries {
            let pipeline = try ChartPipeline.build(query, now: now, limit: 1_000)
            let result = try await runner.run(
                .aggregate(collection: collection, pipeline: pipeline),
                in: MongoNamespace(database: database, collection: collection), client: client)
            let server = ChartPipeline.finish(DashboardData.rows(result), query)
            let demo = ChartPipeline.finish(InMemoryQuery.run(pipeline, on: data[collection] ?? []), query)
            #expect(server.count == demo.count, "\(pipeline)")
            let names = ChartPipeline.names(for: query)
            if let category = names.category {
                // Same categories, in the same order (types may differ: sums of decimals stay decimals on the server).
                #expect(server.map { $0[category] } == demo.map { $0[category] }, "\(pipeline)")
                #expect(server.map { $0["count"] } == demo.map { $0["count"] } || !names.values.contains("count"))
            }
        }

        _ = try await setup.interactive.runCommand(["dropDatabase": 1], database: database)
        await setup.close()
        await client.close()
    }
}

/// The live client's write and read contract against a real server: what it refuses, splits, budgets and confirms.
@Suite(.integrationOnly, .serialized)
struct LiveClientContractIntegrationTests {
    private func connect(options: String = "") async throws -> (any DatabaseClient, MongoNamespace, () async -> Void) {
        let uri = try await TestCluster.shared().uri
        let separator = uri.contains("?") ? "&" : uri.hasSuffix("/") ? "?" : "/?"
        let client = try await LiveDatabaseConnector().connect(
            to: ConnectionProfile(name: "Test", uri: options.isEmpty ? uri : uri + separator + options))
        let namespace = MongoNamespace(database: TestCluster.uniqueDatabaseName(), collection: "items")
        let drop = {
            if let pool = try? await MongoPool.open(uri: uri) {
                _ = try? await pool.command(["dropDatabase": 1], database: namespace.database)
                await pool.close()
            }
            await client.close()
        }
        return (client, namespace, drop)
    }

    @Test(
        "updates without operators, and replacements with them, are refused before they reach the server",
        .spec("EDT-03", "EDT-05", "QRY-10"))
    func writeRules() async throws {
        let (client, namespace, drop) = try await connect()
        let original: BSONDocument = ["_id": 1, "name": "Ann", "plan": "free"]
        _ = try await client.insert([original], into: namespace)
        for update: BSONDocument in [[:], ["plan": "pro"], ["$set": ["plan": "pro"], "name": "Zed"]] {
            await #expect(throws: Problem.self) {
                _ = try await client.update(["_id": 1], with: update, in: namespace, multi: false)
            }
        }
        await #expect(throws: WriteDocumentRules.replacementWithOperators) {
            _ = try await client.replace(["_id": 1], with: ["$set": ["plan": "pro"]], in: namespace)
        }
        #expect(try await client.find(FindQuery(), in: namespace).documents == [original])
        #expect(try await client.replace(["_id": 1], with: ["name": "Bo"], in: namespace).modified == 1)
        #expect(try await client.find(FindQuery(), in: namespace).documents == [["_id": 1, "name": "Bo"]])
        await drop()
    }

    @Test("count compares strings under the query's collation", .spec("DOC-05"))
    func countWithCollation() async throws {
        let (client, namespace, drop) = try await connect()
        _ = try await client.insert(["a", "A", "b"].map { ["name": .string($0)] }, into: namespace)
        let caseInsensitive: BSONDocument = ["locale": "en", "strength": 2]
        #expect(try await client.count(["name": "a"], in: namespace, maxTimeMS: 5_000) == 1)
        #expect(
            try await client.count(["name": "a"], in: namespace, collation: caseInsensitive, maxTimeMS: 5_000) == 2)
        await drop()
    }

    @Test("find stops reading at its byte budget and reports that more may follow", .spec("MCP-32"))
    func findByteBudget() async throws {
        let (client, namespace, drop) = try await connect()
        _ = try await client.insert((0..<10).map { ["_id": .int32(Int32($0))] }, into: namespace)
        let size = (["_id": 0] as BSONDocument).byteCount
        let page = try await client.find(FindQuery(sort: ["_id": 1], limit: 8, maxBytes: size * 3), in: namespace)
        #expect(page.documents.map { $0["_id"] } == [.int32(0), .int32(1), .int32(2)])
        #expect(page.hasMore)
        let rest = try await client.find(FindQuery(sort: ["_id": 1], skip: 8, maxBytes: size * 100), in: namespace)
        #expect(rest.documents.count == 2 && !rest.hasMore)
        await drop()
    }

    @Test(
        "inserts past 100,000 documents or 16 MB go in batches, and an ordered failure stops the rest",
        .spec("EDT-05", "QRY-10"), .timeLimit(.minutes(5)))
    func largeInserts() async throws {
        let (client, namespace, drop) = try await connect()
        let many = (0..<100_050).map { ["_id": .int32(Int32($0))] as BSONDocument }
        #expect(try await client.insert(many, into: namespace).count == 100_050)
        #expect(try await client.count([:], in: namespace, maxTimeMS: 60_000) == 100_050)

        // 20 MB of 1 MB documents: more than one command can carry (16 fit in one).
        let blob = BSONValue.string(String(repeating: "x", count: 1_000_000))
        let big = MongoNamespace(database: namespace.database, collection: "big")
        _ = try await client.insert((0..<20).map { ["_id": .int32(Int32($0)), "blob": blob] }, into: big)
        #expect(try await client.count([:], in: big, maxTimeMS: 60_000) == 20)

        // The second batch repeats an _id: the first batch and the documents before the duplicate stay inserted.
        let ordered = MongoNamespace(database: namespace.database, collection: "ordered")
        let documents = (0..<20).map { index -> BSONDocument in
            ["_id": .int32(Int32(index == 17 ? 2 : index)), "blob": blob]
        }
        let error = await #expect(throws: Problem.self) { _ = try await client.insert(documents, into: ordered) }
        #expect(error?.details?.contains("duplicate key") == true)
        #expect(error?.recoverySuggestion?.contains("17 of 20 documents were inserted") == true)
        #expect(try await client.count([:], in: ordered, maxTimeMS: 60_000) == 17)
        await drop()
    }

    @Test("a connection string's w=0 doesn't hide what Tallhorn's own writes did", .spec("EDT-03", "AGG-03"))
    func unacknowledgedWriteConcern() async throws {
        let (client, namespace, drop) = try await connect(options: "w=0")
        #expect(try await client.insert([["_id": 1, "name": "Ann"]], into: namespace) == [.int32(1)])
        #expect(
            try await client.update(["_id": 1], with: ["$set": ["name": "Bo"]], in: namespace, multi: false)
                == WriteResult(matched: 1, modified: 1))
        // A $merge that fails (the target has the same _id) says so, instead of reading as done.
        let target = MongoNamespace(database: namespace.database, collection: "target")
        _ = try await client.insert([["_id": 1]], into: target)
        await #expect(throws: Problem.self) {
            _ = try await client.aggregate(
                [["$merge": ["into": "target", "whenMatched": "fail"]]], in: namespace, options: AggregateOptions())
        }
        #expect(try await client.delete(["_id": 1], in: namespace, multi: false) == 1)
        await drop()
    }

    @Test(
        "a write or index change the connection's write concern can't confirm fails with the server's reason",
        .spec("EDT-03", "IDX-02"))
    func unsatisfiableWriteConcern() async throws {
        // Three members can't acknowledge w: 5.
        let (client, namespace, drop) = try await connect(options: "w=5&wtimeoutMS=2000")
        let insert = await #expect(throws: Problem.self) { _ = try await client.insert([["_id": 1]], into: namespace) }
        #expect(insert?.title == "The write wasn't confirmed")
        #expect(insert?.message.isEmpty == false)
        await #expect(throws: Problem.self) {
            _ = try await client.update(["_id": 1], with: ["$set": ["a": 1]], in: namespace, multi: false)
        }
        await #expect(throws: Problem.self) { _ = try await client.delete(["_id": 1], in: namespace, multi: false) }
        // Index changes too: the primary makes them, but they aren't confirmed the way the connection asks.
        let created = await #expect(throws: Problem.self) {
            _ = try await client.createIndex(keys: ["a": 1], options: ["name": "a_1"], in: namespace)
        }
        #expect(created?.title == "The write wasn't confirmed")
        let hidden = await #expect(throws: Problem.self) {
            try await client.setIndexHidden(true, named: "a_1", in: namespace)
        }
        #expect(hidden?.title == "The write wasn't confirmed")
        let dropped = await #expect(throws: Problem.self) { try await client.dropIndex(named: "a_1", in: namespace) }
        #expect(dropped?.title == "The write wasn't confirmed")
        await drop()
    }
}

@Test("a pipeline update an older server can't parse explains that MongoDB 5.0 is needed", .spec("EDT-03"))
func pipelineUpdateOnOldServers() throws {
    let unknown = MongoError(domain: .server, code: 168, message: "Unrecognized expression '$getField'")
    let problem = try #require(LiveDatabaseClient.pipelineProblem(for: unknown))
    #expect(problem.title == "This server can't change fields like this one")
    #expect(problem.message.contains("MongoDB 5.0"))
    #expect(problem.details?.contains("$getField") == true)
    #expect(LiveDatabaseClient.pipelineProblem(for: MongoError(domain: .server, code: 40324, message: "x")) != nil)
    // A field pipeline without the 5.0 operators names what 4.2 brought; a 5.0 server at an older feature
    // compatibility version (224) is explained too (QA review D1).
    let older = try #require(
        LiveDatabaseClient.pipelineProblem(
            for: MongoError(domain: .server, code: 40324, message: "Unrecognized pipeline stage name"),
            fieldOperators: false))
    #expect(older.message == "Adding fields in this order needs MongoDB 4.2 or later.")
    #expect(LiveDatabaseClient.pipelineProblem(for: MongoError(domain: .server, code: 224, message: "x")) != nil)
    // Other failures keep their usual explanation.
    #expect(LiveDatabaseClient.pipelineProblem(for: MongoError(domain: .server, code: 11000, message: "dup")) == nil)
    #expect(LiveDatabaseClient.pipelineProblem(for: MongoError(domain: .client, code: 168, message: "x")) == nil)
}
