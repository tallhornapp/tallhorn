import BSONCore
import Foundation
import MongoTestSupport
import SuiteTestSupport
import Testing

@testable import MongoCore

@Test("operation comments are unique by default")
func uniqueComments() {
    #expect(OperationOptions().comment != OperationOptions().comment)
    #expect(OperationOptions().comment.hasPrefix("tallhorn:"))
    #expect(OperationOptions.uniqueComment(prefix: "x").hasPrefix("x:"))
}

@Test("the kill loop stops as soon as the operation has finished")
func killStopsWhenFinished() async throws {
    let pool = try MongoPool(uri: "mongodb://127.0.0.1:1")
    let started = ContinuousClock.now
    await MongoPool.kill(comment: "c", using: pool.control, until: { true }, attempts: nil)
    #expect(ContinuousClock.now - started < .milliseconds(100))
    await pool.close()
}

@Test("server interruption codes are recognised")
func interruptionCodes() {
    #expect(MongoError(domain: .server, code: 11601, message: "").isInterruption)
    #expect(!MongoError(domain: .server, code: 50, message: "").isInterruption)
    #expect(!MongoError(domain: .client, code: 11601, message: "").isInterruption)
}

@Suite(.integrationOnly, .serialized)
struct MongoCursorIntegrationTests {
    let pool: MongoPool
    let database = TestCluster.uniqueDatabaseName()

    init() async throws {
        pool = try await MongoPool.open(uri: try await TestCluster.shared().uri)
        let documents = (0..<2_500).map { BSONValue.document(["_id": .int32(Int32($0)), "n": .int32(Int32($0 % 7))]) }
        for chunk in stride(from: 0, to: documents.count, by: 1_000) {
            let slice = Array(documents[chunk..<min(chunk + 1_000, documents.count)])
            _ = try await pool.command(
                ["insert": "items", "documents": .array(BSONDocument(array: slice))], database: database)
        }
    }

    func tearDown() async {
        _ = try? await pool.command(["dropDatabase": 1], database: database)
        await pool.close()
    }

    @Test("cancelling a slow query kills it on the server and returns promptly", .spec("DOC-09"))
    func cancelSlowQuery() async throws {
        let operation = OperationOptions()
        let task = Task { [pool, database] in
            try await pool.find(
                database: database, collection: "items", filter: ["$where": "sleep(20) || true"], limit: 0,
                operation: operation)
        }
        let started = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(ContinuousClock.now - started < .seconds(5))  // uncancelled it would run for ~50 s

        let remaining = try await pool.aggregate(
            database: "admin", collection: nil,
            pipeline: BSONDocument(array: [
                .document(["$currentOp": .document([:])]),
                .document(["$match": .document(["command.comment": .string(operation.comment)])]),
            ]))
        #expect(remaining.isEmpty)
        await tearDown()
    }

    @Test("aggregate and cursor commands return every document")
    func aggregateAndCursorCommands() async throws {
        let grouped = try await pool.aggregate(
            database: database, collection: "items",
            pipeline: BSONDocument(array: [
                .document(["$group": .document(["_id": "$n", "c": .document(["$sum": 1])])]),
                .document(["$sort": .document(["_id": 1])]),
            ]))
        #expect(grouped.count == 7)
        #expect(grouped[0]["c"] == .int32(358))

        _ = try await pool.command(
            [
                "createIndexes": "items",
                "indexes": .array(BSONDocument(array: [.document(["key": .document(["n": 1]), "name": "n_1"])])),
            ], database: database)
        let indexes = try await pool.interactive.runCursorCommand(["listIndexes": "items"], database: database)
        #expect(indexes.compactMap { if case .string(let n) = $0["name"] { n } else { nil } } == ["_id_", "n_1"])

        let error = await #expect(throws: MongoError.self) {
            _ = try await pool.interactive.runCursorCommand(["listIndexes": "missing"], database: database)
        }
        #expect(error?.code == 26)  // NamespaceNotFound
        await tearDown()
    }

    @Test("streaming reads everything in batches and releases its cursor and worker", .spec("IO-01"))
    func streaming() async throws {
        var batches: [Int] = []
        let total = try await pool.stream(
            database: database, collection: "items",
            source: .find(filter: [:], options: ["sort": .document(["_id": 1])]),
            batchSize: 1_000
        ) { batches.append($0.count) }
        #expect(total == 2_500)
        #expect(batches == [1_000, 1_000, 500])

        let aggregated = try await pool.stream(
            database: database, collection: "items",
            source: .aggregate(
                pipeline: BSONDocument(array: [.document(["$match": .document(["n": 0])])]), options: [:]),
            batchSize: 100
        ) { _ in }
        #expect(aggregated == 358)

        struct Stop: Error {}
        await #expect(throws: Stop.self) {
            try await pool.stream(database: database, collection: "items", source: .find(filter: [:], options: [:])) {
                _ in throw Stop()
            }
        }
        await tearDown()
    }

    @Test(
        "closing the pool while a script cursor and an export stream are open ends both cleanly",
        .spec("QRY-10", "IO-01"), .timeLimit(.minutes(1)))
    func closeWhileReading() async throws {
        // A pool of its own: this one is closed mid-read, like Disconnect during an export or a script.
        let closing = try await MongoPool.open(uri: try await TestCluster.shared().uri)
        let worker = try closing.makeWorker(name: "script")
        let token = try await worker.openFindCursor(
            database: database, collection: "items", filter: [:], options: ["batchSize": 10])
        #expect(try await worker.nextBatch(token, max: 10).documents.count == 10)

        var batches = 0
        await #expect(throws: CancellationError.self) {
            try await closing.stream(
                database: database, collection: "items", source: .find(filter: [:], options: [:]), batchSize: 100
            ) { _ in
                batches += 1
                if batches == 1 { await closing.close() }
            }
        }
        #expect(batches == 1)
        await #expect(throws: CancellationError.self) { _ = try await worker.nextBatch(token, max: 10) }
        #expect(await worker.openCursorCount == 0)
        #expect(throws: CancellationError.self) { _ = try closing.makeWorker(name: "late") }
        await tearDown()
    }

    @Test("cursor tokens: batches, exhaustion, close and unknown tokens")
    func cursorTokens() async throws {
        let worker = try pool.makeWorker(name: "test")
        let token = try await worker.openFindCursor(
            database: database, collection: "items", filter: ["n": 1], options: ["batchSize": 50])
        #expect(await worker.openCursorCount == 1)
        let first = try await worker.nextBatch(token, max: 300)
        #expect(first.documents.count == 300 && !first.isExhausted)
        let rest = try await worker.nextBatch(token, max: 1_000)
        #expect(rest.documents.count == 57 && rest.isExhausted)
        await worker.closeCursor(token)
        await worker.closeCursor(token)
        #expect(await worker.openCursorCount == 0)
        await #expect(throws: CancellationError.self) { _ = try await worker.nextBatch(token, max: 1) }

        let failing = try await worker.openAggregateCursor(
            database: database, collection: "items", pipeline: BSONDocument(array: [.document(["$bogus": 1])]))
        await #expect(throws: MongoError.self) { _ = try await worker.nextBatch(failing, max: 1) }
        _ = try await worker.openFindCursor(database: database, collection: "items", filter: [:])
        await pool.retire(worker)  // closes the still-open cursors
        #expect(await worker.openCursorCount == 0)
        await tearDown()
    }

    @Test("a cursor batch stops at a byte budget, keeping the document that reaches it; the next one carries on")
    func cursorByteBudget() async throws {
        let worker = try pool.makeWorker(name: "test")
        let token = try await worker.openFindCursor(
            database: database, collection: "items", filter: ["_id": ["$lt": 6]], options: ["sort": ["_id": 1]])
        let size = (["_id": .int32(0), "n": .int32(0)] as BSONDocument).byteCount
        func ids(_ batch: (documents: [BSONDocument], isExhausted: Bool)) -> [BSONValue?] {
            batch.documents.map { $0["_id"] }
        }
        let first = try await worker.nextBatch(token, max: 100, maxBytes: size * 2 + 1)
        #expect(ids(first) == [.int32(0), .int32(1), .int32(2)] && !first.isExhausted)
        let second = try await worker.nextBatch(token, max: 2, maxBytes: size * 100)
        #expect(ids(second) == [.int32(3), .int32(4)])
        // No budget (0 or less) reads up to the count; an empty count still makes progress.
        let third = try await worker.nextBatch(token, max: 0, maxBytes: -1)
        #expect(ids(third) == [.int32(5)])
        let rest = try await worker.nextBatch(token, max: 100)
        #expect(rest.documents.isEmpty && rest.isExhausted)
        await pool.retire(worker)
        await tearDown()
    }
}
