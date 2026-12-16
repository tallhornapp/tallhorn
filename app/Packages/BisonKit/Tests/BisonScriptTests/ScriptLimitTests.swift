import BSONCore
import BisonDomain
import BisonDriver
import BisonTestSupport
import Foundation
import MongoCore
import MongoTestSupport
import SuiteCore
import SuiteTestSupport
import Synchronization
import Testing

@testable import BisonScript

/// Runs `script` on the sample catalog through a `RecordingClient`, with the given time limit and batch budget (nil:
/// the environment's default).
private func run(
    _ script: String, maxTimeMS: Int32 = 600_000, batchBytes: Int? = nil,
    documents: [MongoNamespace: [BSONDocument]] = SampleData.documents
) async throws -> (result: ScriptResult, output: [String], client: RecordingClient) {
    let base = try await InMemoryDatabaseConnector(documents: documents)
        .connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let client = RecordingClient(base)
    let output = Mutex<[String]>([])
    var environment = ScriptEnvironment(
        client: client, database: "qa_shop", maxTimeMS: maxTimeMS, confirm: { _, _ in },
        log: { kind, text in if kind == .output { output.withLock { $0.append(text) } } })
    if let batchBytes { environment.batchBytes = batchBytes }
    let result = try await ScriptEngine.run(script, environment: environment)
    return (result, output.withLock { $0 }, client)
}

// MARK: Time limits (L31)

@Test("every call a script makes carries the Settings time limit, writes and metadata included", .spec("QRY-10"))
func everyCallCarriesTheRunsTimeLimit() async throws {
    // A 10-minute limit: a migration's updateMany must not be stopped at a fixed 60 s, half applied.
    let (_, _, client) = try await run(
        """
        db.users.estimatedDocumentCount();
        db.users.getIndexes();
        db.getCollectionNames();
        db.users.find({ plan: "pro" }).explain();
        db.users.aggregate([{ $match: { plan: "pro" } }]).explain();
        db.users.countDocuments({});
        db.users.find({}).limit(2).toArray();
        db.items.insertOne({ _id: 1, n: 1 });
        db.items.insertMany([{ _id: 2, n: 2 }, { _id: 3, n: 3 }]);
        db.items.updateOne({ _id: 1 }, { $set: { n: 10 } });
        db.items.updateMany({}, { $set: { done: true } });
        db.items.replaceOne({ _id: 2 }, { n: 20 });
        db.items.deleteOne({ _id: 3 });
        db.items.deleteMany({ done: true });
        db.items.dropIndex(db.items.createIndex({ n: 1 }));
        """)
    let limits = client.calls.withLock { $0.timeLimits }
    #expect(
        Set(limits.map(\.call)) == [
            "estimatedCount", "listIndexes", "listCollections", "explain", "count", "openCursor", "insert", "update",
            "replace", "delete", "createIndex", "dropIndex",
        ])
    #expect(limits.filter { $0.maxTimeMS != 600_000 }.map(\.call) == [])
}

@Test("a cursor's own time limit applies to its explain", .spec("QRY-10"))
func cursorTimeLimitReachesExplain() async throws {
    let (_, _, client) = try await run(
        """
        db.users.find({ plan: "pro" }).maxTimeMS(1234).explain();
        db.users.aggregate([{ $match: { plan: "pro" } }], { maxTimeMS: 99 }).explain();
        """)
    let explains = client.calls.withLock { $0.timeLimits.filter { $0.call == "explain" }.map(\.maxTimeMS) }
    #expect(explains == [1234, 99])
}

// MARK: Batch budgets (L32)

private let big = MongoNamespace(database: "qa_shop", collection: "big")

/// Ten documents of about 1 KB each, `_id` 0…9.
private let kilobyteDocuments: [BSONDocument] = (0..<10).map {
    ["_id": .int32(Int32($0)), "text": .string(String(repeating: "x", count: 1_000))]
}

@Test("script cursors read batches cut at the byte budget, each continuing where the last stopped", .spec("QRY-10"))
func batchesStopAtTheByteBudget() async throws {
    let size = try #require(kilobyteDocuments.first).byteCount
    // Room for two and a half documents: each batch ends with the third, which reaches the budget.
    let (_, output, client) = try await run(
        "print(db.big.find({}).toArray().map(d => d._id).join(','))", batchBytes: size * 5 / 2,
        documents: [big: kilobyteDocuments])
    #expect(output == ["0,1,2,3,4,5,6,7,8,9"])
    let batches = client.calls.withLock { $0.batches }
    #expect(batches.map(\.count) == [3, 3, 3, 1])
    #expect(batches.allSatisfy { $0.maxBytes == size * 5 / 2 })
}

@Test("scripts read batches of at most 16 MiB by default, as mongosh does", .spec("QRY-10"))
func defaultBatchBudget() async throws {
    let (_, _, client) = try await run("db.users.find({}).toArray().length")
    let budgets = client.calls.withLock { $0.batches.map(\.maxBytes) }
    #expect(!budgets.isEmpty && budgets.allSatisfy { $0 == 16 * 1_024 * 1_024 })
}

// MARK: Against a real server

/// Scripts' writes and explains against a real server: the Settings time limit is the one the server enforces.
@Suite(.integrationOnly, .tags(.integration), .serialized)
struct ScriptLimitIntegrationTests {
    /// 40 documents, `n` 0…39, in a database of their own.
    private func seeded() async throws -> (
        client: any DatabaseClient, database: String, drop: @Sendable () async -> Void
    ) {
        let cluster = try await TestCluster.shared()
        let client = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "Test", uri: cluster.uri))
        let database = TestCluster.uniqueDatabaseName()
        _ = try await client.insert(
            (0..<40).map { ["_id": .int32(Int32($0)), "n": .int32(Int32($0))] },
            into: MongoNamespace(database: database, collection: "items"))
        let uri = cluster.uri
        let drop: @Sendable () async -> Void = {
            if let pool = try? await MongoPool.open(uri: uri) {
                _ = try? await pool.command(["dropDatabase": 1], database: database)
                await pool.close()
            }
            await client.close()
        }
        return (client, database, drop)
    }

    /// The script's printed output.
    private func run(_ script: String, client: any DatabaseClient, database: String, maxTimeMS: Int32) async throws
        -> [String]
    {
        let output = Mutex<[String]>([])
        let environment = ScriptEnvironment(
            client: client, database: database, maxTimeMS: maxTimeMS, confirm: { _, _ in },
            log: { kind, text in if kind == .output { output.withLock { $0.append(text) } } })
        _ = try await ScriptEngine.run(script, environment: environment)
        return output.withLock { $0 }
    }

    /// Matches only `n: 39`, after spending 50 ms on each document: about 2 s for the collection.
    private static let slowFilter =
        #"{ $expr: { $function: { body: "function(n) { sleep(50); return n === 39; }", args: ["$n"], lang: "js" } } }"#

    @Test(
        "a script's write and explain stop at the Settings time limit, and finish under a longer one",
        .spec("QRY-10"), .timeLimit(.minutes(3)))
    func writesFollowTheSetting() async throws {
        let (client, database, drop) = try await seeded()
        defer { Task { await drop() } }
        let update = "db.items.updateOne(\(Self.slowFilter), { $set: { touched: true } })"
        let error = await #expect(throws: ScriptError.self) {
            _ = try await run(update, client: client, database: database, maxTimeMS: 300)
        }
        // A write stopped by its time limit says it may or may not have been applied (it was sent).
        #expect(error?.message.contains("reached the time limit") == true, "\(String(describing: error))")
        _ = try await run(update, client: client, database: database, maxTimeMS: 600_000)
        let touched = try await client.count(
            ["touched": true], in: MongoNamespace(database: database, collection: "items"), maxTimeMS: 10_000)
        #expect(touched == 1)

        // An explain stopped at the limit answers with the error in its execution stats, as in mongosh.
        let explain = """
            const stats = db.items.find(\(Self.slowFilter)).explain().executionStats;
            print(stats.executionSuccess, stats.nReturned, stats.errorCode);
            """
        #expect(try await run(explain, client: client, database: database, maxTimeMS: 300) == ["false 0 50"])
        #expect(try await run(explain, client: client, database: database, maxTimeMS: 600_000) == ["true 1 undefined"])
    }
}
