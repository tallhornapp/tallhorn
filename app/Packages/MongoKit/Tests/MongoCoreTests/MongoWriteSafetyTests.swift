import BSONCore
import CMongo
import Foundation
import MongoTestSupport
import SuiteTestSupport
import Synchronization
import Testing

@testable import MongoCore

// What the driver layer must never do to a user's data: send a write after its cancel, report an unacknowledged
// write as done, cut off an operation that has no time limit, or let a NUL change which namespace a command reaches.

/// A pool whose server can't be reached: anything that tries to send waits out server selection (2 s) and fails with
/// a `MongoError`, so a `CancellationError` or a name refusal proves nothing was attempted.
private func unreachablePool() throws -> MongoPool {
    try MongoPool(
        uri: "mongodb://127.0.0.1:1/?connectTimeoutMS=200",
        configuration: MongoPool.Configuration(serverSelectionTimeoutMS: 2_000))
}

private let oneDocument: BSONDocument = [
    "insert": "c", "documents": .array(BSONDocument(array: [.document(["_id": 1])])),
]

/// Counts calls from any thread.
private final class Counter: Sendable {
    private let value = Atomic(0)
    func increment() -> Int { value.add(1, ordering: .relaxed).newValue }
    var count: Int { value.load(ordering: .relaxed) }
}

@Test(
    "a worker sends nothing for a task that was cancelled while it waited: no command, write, cursor or getMore",
    .spec("DOC-09"), .timeLimit(.minutes(1)))
func cancelledWorkIsNeverSent() async throws {
    let pool = try unreachablePool()
    let worker = pool.interactive
    // Opening a find cursor sends nothing: the find goes with its first batch.
    let token = try await worker.openFindCursor(database: "d", collection: "c", filter: [:])
    let out = BSONDocument(array: [.document(["$out": "x"])])
    let calls: [@Sendable () async throws -> Void] = [
        { _ = try await worker.runWriteCommand(oneDocument, database: "d") },
        { _ = try await worker.runCommand(["ping": 1], database: "d") },
        { _ = try await worker.find(database: "d", collection: "c", filter: [:], options: [:], limit: 1) },
        { _ = try await worker.aggregate(database: "d", collection: "c", pipeline: BSONDocument(array: [])) },
        { _ = try await worker.aggregate(database: "d", collection: "c", pipeline: out) },
        { _ = try await worker.openAggregateCursor(database: "d", collection: "c", pipeline: out) },
        { _ = try await worker.runCursorCommand(["listIndexes": "c"], database: "d") },
        { _ = try await worker.listCollections(database: "d") },
        { _ = try await worker.estimatedDocumentCount(database: "d", collection: "c") },
        { _ = try await worker.nextBatch(token, max: 1) },
    ]
    for (index, call) in calls.enumerated() {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await call()
        }
        await #expect(throws: CancellationError.self, "call \(index)") { try await task.value }
    }
    await pool.close()
}

@Test("a cancelled write is looked for until it has finished; a cancelled read only briefly", .spec("DOC-09"))
func killLooksForWritesUntilTheyFinish() async throws {
    let pool = try unreachablePool()
    // The operation never shows up (nothing is reachable), so only `until` ends the search.
    let write = Counter()
    await MongoPool.kill(
        comment: "tallhorn:w", using: pool.control, until: { write.increment() > 50 }, attempts: nil,
        pause: { _ in .zero })
    #expect(write.count == 51)
    let read = Counter()
    await MongoPool.kill(
        comment: "tallhorn:r", using: pool.control, until: { read.increment() > 50 },
        attempts: MongoPool.readKillAttempts, pause: { _ in .zero })
    #expect(read.count == MongoPool.readKillAttempts)
    // Often at first, then every half second, then every 5 s while it waits behind other work.
    #expect(MongoPool.killPause(after: 0) == .milliseconds(50))
    #expect(MongoPool.killPause(after: MongoPool.readKillAttempts - 1) == .milliseconds(50))
    #expect(MongoPool.killPause(after: MongoPool.readKillAttempts) == .milliseconds(500))
    #expect(MongoPool.killPause(after: MongoPool.readKillAttempts * 2) == .seconds(5))
    #expect(MongoPool.killPause(after: 10_000) == .seconds(5))
    await pool.close()
}

@Test(
    "a cancelled write that the server interrupted reports the interruption: it had started", .spec("EDT-05"),
    .timeLimit(.minutes(1)))
func interruptedWriteIsNotAPlainCancel() async throws {
    let pool = try unreachablePool()
    let interrupted = MongoError(domain: .server, rawDomain: 17, code: 11601, message: "operation was interrupted")
    for writes in [false, true] {
        let task = Task {
            try await pool.cancellable(OperationOptions(), writes: writes) { () async throws -> Int in
                withUnsafeCurrentTask { $0?.cancel() }  // the cancel arrives, and the server kills the operation
                throw interrupted
            }
        }
        if writes {
            let error = await #expect(throws: MongoError.self) { _ = try await task.value }
            #expect(error?.interruption == .interrupted)
        } else {
            await #expect(throws: CancellationError.self) { _ = try await task.value }
        }
    }
    await pool.close()
}

@Test("an operation stopped after it was sent is told apart from one refused before it ran", .spec("EDT-05"))
func interruptionKinds() {
    func server(_ code: UInt32) -> MongoError { MongoError(domain: .server, rawDomain: 17, code: code, message: "m") }
    func client(_ domain: mongoc_error_domain_t, _ code: UInt32) -> MongoError {
        MongoError(domain: .client, rawDomain: domain.rawValue, code: code, message: "m")
    }
    #expect(server(50).interruption == .timeLimit)
    #expect(server(262).interruption == .timeLimit)
    for code: UInt32 in [11601, 11602, 11600, 91, 189, 237, 175] {
        #expect(server(code).interruption == .interrupted, "\(code)")
    }
    for code: UInt32 in [2, 13, 11000, 121, 10107] { #expect(server(code).interruption == nil, "\(code)") }
    #expect(client(MONGOC_ERROR_STREAM, MONGOC_ERROR_STREAM_SOCKET.rawValue).interruption == .connectionLost)
    // A connection that couldn't be made, or no server to choose, never carried the operation.
    for code in [MONGOC_ERROR_STREAM_CONNECT, MONGOC_ERROR_STREAM_NAME_RESOLUTION, MONGOC_ERROR_STREAM_NOT_ESTABLISHED]
    {
        #expect(client(MONGOC_ERROR_STREAM, code.rawValue).interruption == nil)
    }
    #expect(client(MONGOC_ERROR_SERVER_SELECTION, MONGOC_ERROR_SERVER_SELECTION_FAILURE.rawValue).interruption == nil)
    // A write-concern error's reply says the write was applied; it's explained on its own.
    #expect(MongoError(domain: .writeConcern, code: 50, message: "m").interruption == nil)
}

@Test(
    "a database or collection name with a NUL is refused before it becomes a C string", .spec("EDT-05"),
    .timeLimit(.minutes(1)))
func namesWithNULAreRefused() async throws {
    let pool = try unreachablePool()
    let worker = pool.interactive
    let bad = "prod\u{0}_sandbox"
    let pipeline = BSONDocument(array: [])
    let calls: [(MongoError.NameKind, @Sendable () async throws -> Void)] = [
        (.database, { _ = try await worker.runCommand(["ping": 1], database: bad) }),
        (.database, { _ = try await worker.runWriteCommand(oneDocument, database: bad) }),
        (.database, { _ = try await pool.writeCommand(oneDocument, database: bad, ownWorker: true) }),
        (.database, { _ = try await worker.find(database: bad, collection: "c", filter: [:], options: [:], limit: 1) }),
        (
            .collection,
            { _ = try await worker.find(database: "d", collection: bad, filter: [:], options: [:], limit: 1) }
        ),
        (.collection, { _ = try await worker.aggregate(database: "d", collection: bad, pipeline: pipeline) }),
        (.database, { _ = try await worker.aggregate(database: bad, collection: nil, pipeline: pipeline) }),
        (.database, { _ = try await worker.runCursorCommand(["listIndexes": "c"], database: bad) }),
        (.database, { _ = try await worker.listCollections(database: bad) }),
        (.collection, { _ = try await worker.estimatedDocumentCount(database: "d", collection: bad) }),
        (.collection, { _ = try await worker.openFindCursor(database: "d", collection: bad, filter: [:]) }),
        (.database, { _ = try await worker.openAggregateCursor(database: bad, collection: "c", pipeline: pipeline) }),
    ]
    for (index, (kind, call)) in calls.enumerated() {
        let error = await #expect(throws: MongoError.self, "call \(index)") { try await call() }
        #expect(error == MongoError.invalidName(kind), "call \(index)")
    }
    let problem = MongoError.invalidName(.database).problem(host: "h")
    #expect(problem.title == "The name isn't valid")
    #expect(problem.message == "Database names can't contain a NUL character.")
    #expect(MongoError.invalidName(.collection).message == "Collection names can't contain a NUL character.")
    #expect(await worker.openCursorCount == 0)
    await pool.close()
}

@Test("only a last $out or $merge stage makes a pipeline write, as libmongoc decides", .spec("AGG-03"))
func writeStageDetection() {
    func pipeline(_ stages: BSONValue...) -> BSONDocument { BSONDocument(array: stages) }
    #expect(MongoWorker.endsWithWriteStage(pipeline(.document(["$match": [:]]), .document(["$out": "x"]))))
    #expect(MongoWorker.endsWithWriteStage(pipeline(.document(["$merge": ["into": "x"]]))))
    // Anywhere else the server refuses it before anything is written.
    #expect(!MongoWorker.endsWithWriteStage(pipeline(.document(["$out": "x"]), .document(["$match": [:]]))))
    #expect(!MongoWorker.endsWithWriteStage(pipeline()))
    #expect(!MongoWorker.endsWithWriteStage(pipeline(.document(["$match": ["$out": 1]]), .int32(1))))
}

/// Against a real deployment.
@Suite(.integrationOnly, .tags(.integration), .serialized)
struct MongoWriteSafetyIntegrationTests {
    private static func uri(adding option: String? = nil) async throws -> String {
        let uri = try await TestCluster.shared().uri
        return option.map { MongoPoolIntegrationTests.uri(uri, adding: $0) } ?? uri
    }

    @Test(
        "a write cancelled while it waits behind a busy worker is never sent", .spec("DOC-09", "EDT-05"),
        .timeLimit(.minutes(2)))
    func queuedWriteCancelledIsNeverSent() async throws {
        let pool = try await MongoPool.open(uri: try await Self.uri())
        let observer = try await MongoPool.open(uri: try await Self.uri())
        let database = TestCluster.uniqueDatabaseName()
        let documents = BSONDocument(array: (0..<20).map { .document(["i": .int32(Int32($0))]) })
        _ = try await observer.writeCommand(["insert": "slow", "documents": .array(documents)], database: database)
        // About 2 s on the interactive worker: longer than a read's cancel looks for its operation.
        let busyOperation = OperationOptions()
        let busy = Task {
            try await pool.find(
                database: database, collection: "slow", filter: ["$where": "sleep(100) || true"], limit: 0,
                operation: busyOperation)
        }
        while try await MongoPoolIntegrationTests.running(busyOperation.comment, pool: observer) == 0 {
            await Task.yield()
        }
        // As `writeCommand` sends it, with a mark once it's on its way to the busy worker.
        let queued = Flag()
        let write = Task {
            try await pool.cancellable(OperationOptions(), writes: true) {
                queued.set()
                return try await pool.interactive.runWriteCommand(
                    ["insert": "target", "documents": .array(BSONDocument(array: [.document(["_id": 1])]))],
                    database: database)
            }
        }
        while !queued.isSet {
            try Task.checkCancellation()  // the test's time limit ends the wait
            await Task.yield()
        }
        write.cancel()
        #expect(try await busy.value.count == 20)
        await #expect(throws: CancellationError.self) { _ = try await write.value }
        #expect(try await observer.find(database: database, collection: "target", filter: [:], limit: 0).isEmpty)
        _ = try await observer.command(["dropDatabase": 1], database: database)
        await observer.close()
        await pool.close()
    }

    @Test(
        "an operation without a time limit isn't cut off by the connection's socket timeout", .spec("DOC-09"),
        .timeLimit(.minutes(2)))
    func noTimeLimitMeansNoSocketTimeout() async throws {
        // A 1 s socket timeout stands in for the default 5 minutes an index build can outlast.
        let pool = try await MongoPool.open(uri: try await Self.uri(adding: "socketTimeoutMS=1000"))
        let database = TestCluster.uniqueDatabaseName()
        _ = try await pool.writeCommand(
            ["insert": "slow", "documents": .array(BSONDocument(array: [.document(["a": 1])]))], database: database)
        let found = try await pool.find(
            database: database, collection: "slow", filter: ["$where": "sleep(1500) || true"], limit: 0,
            operation: OperationOptions(maxTimeMS: 0))
        #expect(found.count == 1)
        // A time limit still gives the socket that limit and a grace period.
        let limited = try await pool.find(
            database: database, collection: "slow", filter: ["$where": "sleep(1500) || true"], limit: 0,
            operation: OperationOptions(maxTimeMS: 60_000))
        #expect(limited.count == 1)
        _ = try await pool.command(["dropDatabase": 1], database: database)
        await pool.close()
    }

    @Test(
        "a cancel that arrives after $out ran reads its reply, never reporting the finished write as not sent",
        .spec("AGG-03", "DOC-09"), .timeLimit(.minutes(2)))
    func finishedWriteIsntReadAsCancelled() async throws {
        let pool = try await MongoPool.open(uri: try await Self.uri())
        let database = TestCluster.uniqueDatabaseName()
        _ = try await pool.writeCommand(
            ["insert": "source", "documents": .array(BSONDocument(array: [.document(["_id": 1])]))],
            database: database)
        let worker = try pool.makeWorker(name: "wrote")
        let read = Task {
            let token = try await worker.openAggregateCursor(
                database: database, collection: "source", pipeline: BSONDocument(array: [.document(["$out": "copy"])]))
            // Cancelled once the write has run: what's left is reading the reply already here.
            withUnsafeCurrentTask { $0?.cancel() }
            let batch = try await worker.nextBatch(token, max: 10)
            await worker.closeCursor(token)
            return batch.isExhausted
        }
        #expect(try await read.value, "the reply is read, not a CancellationError")
        #expect(try await pool.find(database: database, collection: "copy", filter: [:], limit: 0).count == 1)
        await pool.retire(worker)
        _ = try await pool.command(["dropDatabase": 1], database: database)
        await pool.close()
    }

    @Test(
        "$out and $merge are acknowledged writes, whatever the connection's w", .spec("AGG-03"), .timeLimit(.minutes(2))
    )
    func writeStagesAreAcknowledged() async throws {
        let setup = try await MongoPool.open(uri: try await Self.uri())
        let database = TestCluster.uniqueDatabaseName()
        let two = BSONDocument(array: [.document(["_id": 1]), .document(["_id": 2])])
        _ = try await setup.writeCommand(["insert": "source", "documents": .array(two)], database: database)
        _ = try await setup.writeCommand(
            ["insert": "taken", "documents": .array(BSONDocument(array: [.document(["_id": 1])]))], database: database)

        let fireAndForget = try await MongoPool.open(uri: try await Self.uri(adding: "w=0"))
        // The target already has _id 1: the $merge fails, and says so instead of reading as done.
        let failing = BSONDocument(array: [.document(["$merge": ["into": "taken", "whenMatched": "fail"]])])
        let refused = await #expect(throws: MongoError.self) {
            _ = try await fireAndForget.aggregate(database: database, collection: "source", pipeline: failing)
        }
        #expect(refused?.domain == .server)
        // An $out that returns has written everything.
        _ = try await fireAndForget.aggregate(
            database: database, collection: "source", pipeline: BSONDocument(array: [.document(["$out": "copy"])]))
        #expect(try await setup.find(database: database, collection: "copy", filter: [:], limit: 0).count == 2)

        // Three members can't acknowledge w: 5: the write-concern error fails it, as it fails a plain write.
        let strict = try await MongoPool.open(uri: try await Self.uri(adding: "w=5&wtimeoutMS=2000"))
        let unconfirmed = await #expect(throws: MongoError.self) {
            _ = try await strict.aggregate(
                database: database, collection: "source", pipeline: BSONDocument(array: [.document(["$out": "c2"])]))
        }
        #expect(unconfirmed?.domain == .writeConcern)
        // Through a cursor (scripts, exports) as well.
        let worker = try strict.makeWorker(name: "cursor")
        let throughCursor = await #expect(throws: MongoError.self) {
            _ = try await worker.openAggregateCursor(
                database: database, collection: "source", pipeline: BSONDocument(array: [.document(["$merge": "c3"])]))
        }
        #expect(throughCursor?.domain == .writeConcern)
        await strict.retire(worker)
        // A pipeline without a write stage still reads as before.
        #expect(
            try await strict.aggregate(
                database: database, collection: "source", pipeline: BSONDocument(array: [.document(["$match": [:]])])
            ).count == 2)

        _ = try await setup.command(["dropDatabase": 1], database: database)
        for pool in [strict, fireAndForget, setup] { await pool.close() }
    }

    @Test(
        "a write on a worker of its own doesn't wait for the interactive worker, and gives the worker back",
        .spec("IDX-02"), .timeLimit(.minutes(2)))
    func writeOnItsOwnWorker() async throws {
        let pool = try await MongoPool.open(uri: try await Self.uri())
        let observer = try await MongoPool.open(uri: try await Self.uri())
        let database = TestCluster.uniqueDatabaseName()
        let documents = BSONDocument(array: (0..<20).map { .document(["a": .int32(Int32($0))]) })
        _ = try await observer.writeCommand(["insert": "items", "documents": .array(documents)], database: database)
        // The interactive worker is busy for about 2 s.
        let busyOperation = OperationOptions()
        let busy = Task {
            try await pool.find(
                database: database, collection: "items", filter: ["$where": "sleep(100) || true"], limit: 0,
                operation: busyOperation)
        }
        while try await MongoPoolIntegrationTests.running(busyOperation.comment, pool: observer) == 0 {
            await Task.yield()
        }
        let created = try await pool.writeCommand(
            [
                "createIndexes": "items",
                "indexes": .array(BSONDocument(array: [.document(["key": ["a": 1], "name": "a_1"])])),
            ], database: database, operation: OperationOptions(maxTimeMS: 0), ownWorker: true)
        #expect(created["ok"] != nil)
        // Built while the interactive worker's find was still running.
        #expect(try await MongoPoolIntegrationTests.running(busyOperation.comment, pool: observer) == 1)
        #expect(try await busy.value.count == 20)
        // Its worker went back: every extra one can be made again.
        let workers = try (0..<5).map { try pool.makeWorker(name: "w\($0)") }
        for worker in workers { await pool.retire(worker) }
        _ = try await observer.command(["dropDatabase": 1], database: database)
        await observer.close()
        await pool.close()
    }
}
