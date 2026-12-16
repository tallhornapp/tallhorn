import BSONCore
import Foundation
import MongoCore
import MongoTestSupport
import SuiteCore
import SuiteTestSupport
import Testing

@testable import BisonDomain
@testable import BisonDriver

private func server(_ code: UInt32) -> MongoError {
    MongoError(domain: .server, rawDomain: 17, code: code, message: "m")
}

private let updateMany = WriteKind(operation: .update, affectsMany: true)
private let deleteOne = WriteKind(operation: .delete, affectsMany: false)

@Test(
    "a write stopped after it was sent says plainly what may have been applied, and to check first",
    .spec("EDT-05", "EDT-06", "AGG-03"))
func interruptedWriteProblems() {
    let changed = InterruptedWrite.problem(updateMany, cause: .cancelled, details: "d")
    #expect(changed.title == "The update was interrupted")
    #expect(
        changed.message == "It was cancelled after it reached the server. Some documents may already have been changed."
    )
    #expect(changed.recoverySuggestion == "Check the collection before running it again.")
    #expect(changed.details == "d")

    let deleted = InterruptedWrite.problem(
        WriteKind(operation: .delete, affectsMany: true), cause: .timeLimit, details: nil)
    #expect(deleted.title == "The delete was interrupted")
    #expect(
        deleted.message
            == "The server stopped it when it reached the time limit. Some documents may already have been deleted.")

    let written = InterruptedWrite.problem(
        WriteKind(operation: .aggregate, affectsMany: true), cause: .connectionLost, details: nil)
    #expect(written.title == "The pipeline was interrupted")
    #expect(
        written.message
            == "The connection to the server was lost before it answered. Some documents may already have been written to its output collection."
    )

    // One document: applied or not, but not partly.
    let one = InterruptedWrite.problem(deleteOne, cause: .interrupted, details: nil)
    #expect(one.title == "The delete was interrupted")
    #expect(one.message == "The server stopped it before it finished. The change may or may not have been applied.")
    #expect(one.recoverySuggestion == "Check the document before trying again.")

    let insertMany = WriteKind(operation: .insert, affectsMany: true)
    let atLeast = InterruptedWrite.problem(insertMany, cause: .cancelled, details: nil, insertedAtLeast: (5, 10))
    #expect(atLeast.title == "The insert was interrupted")
    #expect(atLeast.message.hasSuffix("At least 5 of 10 documents were inserted, and more may have been."))
    #expect(
        InterruptedWrite.problem(insertMany, cause: .timeLimit, details: nil).message.hasSuffix(
            "Some documents may already have been inserted."))

    let betweenBatches = InterruptedWrite.cancelledBetweenBatches(inserted: 5, of: 10)
    #expect(betweenBatches.title == "The insert was interrupted")
    #expect(betweenBatches.message == "5 of 10 documents were inserted before it was cancelled.")
    #expect(betweenBatches.recoverySuggestion == "Check the collection before running it again.")
}

@Test("a kill counts as the user's cancel only when the task was cancelled; other failures aren't interruptions")
func interruptionCauses() {
    #expect(InterruptedWrite.cause(of: server(11601), cancelled: true) == .cancelled)
    #expect(InterruptedWrite.cause(of: server(11601), cancelled: false) == .interrupted)
    #expect(InterruptedWrite.cause(of: server(11602), cancelled: false) == .interrupted)  // a step-down
    #expect(InterruptedWrite.cause(of: server(50), cancelled: true) == .timeLimit)
    #expect(InterruptedWrite.cause(of: server(11000), cancelled: true) == nil)
    #expect(
        InterruptedWrite.cause(of: MongoError(domain: .writeConcern, code: 64, message: "m"), cancelled: true) == nil)
}

@Test(
    "a failed write: not sent stays a cancel, stopped after sending says so, anything else is explained",
    .spec("EDT-05", "EDT-06", "DOC-09"))
func writeFailures() {
    #expect(
        LiveDatabaseClient.writeFailure(CancellationError(), kind: updateMany, cancelled: true, host: "h")
            is CancellationError)
    let killed =
        LiveDatabaseClient.writeFailure(server(11601), kind: updateMany, cancelled: true, host: "h") as? Problem
    #expect(killed?.title == "The update was interrupted")
    #expect(killed?.message.hasSuffix("Some documents may already have been changed.") == true)
    #expect(killed?.details == "m (server code 11601)")
    // Before, a time limit read "The query took too long. Narrow the filter", inviting a second run.
    let timedOut = LiveDatabaseClient.writeFailure(server(50), kind: deleteOne, cancelled: false, host: "h") as? Problem
    #expect(
        timedOut?.message
            == "The server stopped it when it reached the time limit. The change may or may not have been applied.")
    let duplicate = LiveDatabaseClient.writeFailure(server(11000), kind: deleteOne, cancelled: false, host: "h")
    #expect((duplicate as? Problem)?.title == "A document with this value already exists")
    let interpreted = LiveDatabaseClient.writeFailure(
        server(168), kind: deleteOne, cancelled: false, host: "h", interpret: { _ in Problem(title: "x", message: "y") }
    )
    #expect((interpreted as? Problem)?.title == "x")
    let unconfirmed = LiveDatabaseClient.writeFailure(
        MongoError(domain: .writeConcern, code: 64, message: "waiting for replication timed out"), kind: updateMany,
        cancelled: false, host: "h")
    #expect((unconfirmed as? Problem)?.title == "The write wasn't confirmed")
    #expect(
        (LiveDatabaseClient.writeFailure(CocoaError(.fileNoSuchFile), kind: updateMany, cancelled: false, host: "h")
            as? Problem)?.title == "Something went wrong")
}

@Test("an insert that fails partway says how many documents went in, exactly or at least", .spec("EDT-05"))
func insertFailures() {
    func failure(_ error: any Error, inserted: Int64, of total: Int = 10, cancelled: Bool = false) -> Problem? {
        LiveDatabaseClient.insertFailure(error, inserted: inserted, of: total, cancelled: cancelled, host: "h")
            as? Problem
    }
    // Cancelled before the first batch was sent: nothing happened.
    #expect(
        LiveDatabaseClient.insertFailure(CancellationError(), inserted: 0, of: 10, cancelled: true, host: "h")
            is CancellationError)
    // Cancelled between batches: what went in is known exactly (the count was lost before).
    #expect(
        failure(CancellationError(), inserted: 4, cancelled: true)?.message
            == "4 of 10 documents were inserted before it was cancelled.")
    // Stopped while a batch ran: that batch may have gone in, in part.
    let stopped = failure(server(11601), inserted: 4, cancelled: true)
    #expect(stopped?.title == "The insert was interrupted")
    #expect(
        stopped?.message
            == "It was cancelled after it reached the server. At least 4 of 10 documents were inserted, and more may have been."
    )
    #expect(
        failure(server(50), inserted: 0)?.message.hasSuffix("Some documents may already have been inserted.") == true)
    #expect(
        failure(server(50), inserted: 0, of: 1)?.message.hasSuffix("The change may or may not have been applied.")
            == true)
    // A batch applied but not confirmed: "at least", not an exact count.
    let unconfirmed = failure(MongoError(domain: .writeConcern, code: 64, message: "timed out"), inserted: 4)
    #expect(unconfirmed?.title == "The write wasn't confirmed")
    #expect(
        unconfirmed?.recoverySuggestion?.hasSuffix("At least 4 of 10 documents were inserted, and more may have been.")
            == true)
    // A write error stops an ordered batch where the server says: exact.
    let duplicate = failure(server(11000), inserted: 4)
    #expect(duplicate?.recoverySuggestion?.hasSuffix("4 of 10 documents were inserted before this error.") == true)
    #expect(failure(server(11000), inserted: 0)?.recoverySuggestion?.contains("inserted") == false)
    #expect(
        failure(CocoaError(.fileNoSuchFile), inserted: 2)?.recoverySuggestion
            == "2 of 10 documents were inserted before this error.")
}

@Test(
    "explain refuses a pipeline with $out or $merge anywhere before sending anything", .spec("EXP-01", "AGG-03"),
    .timeLimit(.minutes(1)))
func explainRefusesWriteStages() async throws {
    // Nothing answers here: a request that got as far as the network would fail with "Can't reach" after 2 s.
    let pool = try await MongoPool.open(
        uri: "mongodb://127.0.0.1:1/?connectTimeoutMS=200&serverSelectionTimeoutMS=2000")
    let client = LiveDatabaseClient(pool: pool, host: "h")
    let namespace = MongoNamespace(database: "d", collection: "c")
    let pipelines: [[BSONDocument]] = [
        [["$out": "x"]], [["$match": [:]], ["$merge": ["into": "x"]]],
        [["$lookup": ["from": "y", "as": "z", "pipeline": .array(BSONDocument(array: [["$out": "x"]]))]]],
    ]
    for pipeline in pipelines {
        let error = await #expect(throws: Problem.self) {
            _ = try await client.explain(.aggregate(pipeline), in: namespace, maxTimeMS: 5_000)
        }
        #expect(error == LiveDatabaseClient.explainRefusesWriteStages, "\(pipeline)")
    }
    #expect(LiveDatabaseClient.explainRefusesWriteStages.title == "Pipelines that write can't be explained")
    await client.close()
}

/// Against a real deployment: writes stopped partway say so, and nothing that only explains writes.
@Suite(.integrationOnly, .tags(.integration), .serialized)
struct InterruptedWriteIntegrationTests {
    /// Each document costs the server 50 ms: 40 of them take about 2 s.
    private static func slow(matches: Bool) -> BSONDocument {
        [
            "$expr": [
                "$function": [
                    "body": .string("function() { sleep(50); return \(matches); }"),
                    "args": .array(BSONDocument(array: [])), "lang": "js",
                ]
            ]
        ]
    }

    @Test(
        "an updateMany cancelled after it reached the server says some documents may have changed",
        .spec("EDT-05", "DOC-09"), .timeLimit(.minutes(2)))
    func cancelledUpdateManySaysSo() async throws {
        let (client, namespace, observer, drop) = try await seeded(count: 40)
        let update = Task {
            try await client.update(
                Self.slow(matches: true), with: ["$inc": ["n": 1]], in: namespace, multi: true, maxTimeMS: 600_000)
        }
        while try await running(in: namespace, pool: observer) == 0 { await Task.yield() }
        update.cancel()
        let problem = await #expect(throws: Problem.self) { _ = try await update.value }
        #expect(problem?.title == "The update was interrupted")
        #expect(
            problem?.message
                == "It was cancelled after it reached the server. Some documents may already have been changed.")
        #expect(problem?.recoverySuggestion == "Check the collection before running it again.")
        await drop()
    }

    @Test(
        "a single update, and a pipeline that writes, stopped at the time limit say what may have happened",
        .spec("EDT-06", "AGG-03"), .timeLimit(.minutes(2)))
    func timeLimitedWritesSaySo() async throws {
        let (client, namespace, _, drop) = try await seeded(count: 40)
        let single = await #expect(throws: Problem.self) {
            _ = try await client.update(
                Self.slow(matches: false), with: ["$set": ["a": 1]], in: namespace, multi: false, maxTimeMS: 300)
        }
        #expect(single?.title == "The update was interrupted")
        #expect(
            single?.message
                == "The server stopped it when it reached the time limit. The change may or may not have been applied.")
        let written = await #expect(throws: Problem.self) {
            _ = try await client.aggregate(
                [["$match": .document(Self.slow(matches: true))], ["$out": "copy"]], in: namespace,
                options: AggregateOptions(maxTimeMS: 300))
        }
        #expect(written?.title == "The pipeline was interrupted")
        #expect(
            written?.message.hasSuffix("Some documents may already have been written to its output collection.") == true
        )
        // A read stopped at its limit is explained as before.
        let read = await #expect(throws: Problem.self) {
            _ = try await client.aggregate(
                [["$match": .document(Self.slow(matches: true))]], in: namespace,
                options: AggregateOptions(maxTimeMS: 300))
        }
        #expect(read?.title == "The query took too long")
        await drop()
    }

    @Test(
        "explain of a pipeline with $out or $merge is refused and writes nothing", .spec("EXP-01", "AGG-03"),
        .timeLimit(.minutes(2)))
    func explainNeverWrites() async throws {
        let (client, namespace, observer, drop) = try await seeded(count: 3)
        for pipeline: [BSONDocument] in [[["$out": "x"]], [["$merge": "x"]]] {
            let error = await #expect(throws: Problem.self) {
                _ = try await client.explain(.aggregate(pipeline), in: namespace, maxTimeMS: 10_000)
            }
            #expect(error?.title == "Pipelines that write can't be explained")
        }
        let collections = try await observer.metadata.listCollections(database: namespace.database)
        #expect(collections.compactMap { $0["name"]?.asString } == ["items"])
        await drop()
    }

    /// How many operations the server runs on `namespace`.
    private func running(in namespace: MongoNamespace, pool: MongoPool) async throws -> Int {
        let reply = try await pool.command(
            ["currentOp": 1, "ns": .string("\(namespace.database).\(namespace.collection)")], database: "admin")
        guard case .array(let operations)? = reply["inprog"] else { return 0 }
        return operations.count
    }

    private func seeded(count: Int) async throws -> (any DatabaseClient, MongoNamespace, MongoPool, () async -> Void) {
        let uri = try await TestCluster.shared().uri
        let client = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "Test", uri: uri))
        let namespace = MongoNamespace(database: TestCluster.uniqueDatabaseName(), collection: "items")
        _ = try await client.insert((0..<count).map { ["n": .int32(Int32($0))] }, into: namespace)
        let observer = try await MongoPool.open(uri: uri)
        let drop = {
            _ = try? await observer.command(["dropDatabase": 1], database: namespace.database)
            await observer.close()
            await client.close()
        }
        return (client, namespace, observer, drop)
    }
}
