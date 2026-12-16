import BSONCore
import BisonDomain
import Foundation
import MongoCore
import MongoTestSupport
import SuiteCore
import SuiteTestSupport
import Testing

@testable import BisonDriver

/// A script's cursor session against a real server (QRY-10): real cursors read batch by batch, every call bounded by
/// its time limit, cancellation killing the server operation, and nothing usable after `finish`.
@Suite(.integrationOnly, .tags(.integration), .serialized)
struct LiveCursorSessionIntegrationTests {
    @Test("cursors read in batches, stop when exhausted, and close", .spec("QRY-10"), .timeLimit(.minutes(3)))
    func batches() async throws {
        let (client, namespace, drop) = try await seeded(count: 25)
        let session = client.cursorSession()
        let find = try await session.open(
            .find(FindQuery(filter: [:], sort: ["n": 1])), in: namespace, maxTimeMS: 10_000)
        var seen: [BSONValue?] = []
        var sizes: [Int] = []
        while true {
            let (documents, exhausted) = try await session.next(find, max: 10)
            sizes.append(documents.count)
            seen += documents.map { $0["n"] }
            if exhausted { break }
        }
        #expect(sizes.reduce(0, +) == 25 && sizes.first == 10)
        #expect(seen == (0..<25).map { .int32(Int32($0)) })

        let aggregate = try await session.open(
            .aggregate([["$match": ["n": ["$gte": 20]]], ["$sort": ["n": -1]]]), in: namespace, maxTimeMS: 10_000)
        let (top, _) = try await session.next(aggregate, max: 2)
        #expect(top.map { $0["n"] } == [.int32(24), .int32(23)])
        await session.close(aggregate)
        await session.close(aggregate)  // unknown ids are ignored
        await #expect(throws: (any Error).self) { _ = try await session.next(aggregate, max: 2) }

        await session.finish()
        await #expect(throws: (any Error).self) {
            _ = try await session.open(.find(FindQuery(filter: [:])), in: namespace, maxTimeMS: 1_000)
        }
        await drop()
    }

    @Test(
        "a batch of large documents stops at its byte budget, and the next continues where it stopped",
        .spec("QRY-10"), .timeLimit(.minutes(3)))
    func byteBudget() async throws {
        let (client, namespace, drop) = try await seeded(count: 0)
        // Six documents of about 1 MB; a budget of 2.5 MB ends each batch with the third.
        let blob = BSONValue.string(String(repeating: "x", count: 1_000_000))
        _ = try await client.insert((0..<6).map { ["_id": .int32(Int32($0)), "blob": blob] }, into: namespace)
        let session = client.cursorSession()
        let cursor = try await session.open(
            .find(FindQuery(filter: [:], sort: ["_id": 1])), in: namespace, maxTimeMS: 10_000)
        let first = try await session.next(cursor, max: 1_000, maxBytes: 2_500_000)
        #expect(first.documents.map { $0["_id"] } == [.int32(0), .int32(1), .int32(2)] && !first.isExhausted)
        let second = try await session.next(cursor, max: 1_000, maxBytes: 2_500_000)
        #expect(second.documents.map { $0["_id"] } == [.int32(3), .int32(4), .int32(5)])
        let last = try await session.next(cursor, max: 1_000, maxBytes: 2_500_000)
        #expect(last.documents.isEmpty && last.isExhausted)
        await session.finish()
        await drop()
    }

    @Test("a slow read stops at its time limit", .spec("QRY-10"), .timeLimit(.minutes(3)))
    func timeLimit() async throws {
        let (client, namespace, drop) = try await seeded(count: 50)
        let session = client.cursorSession()
        let clock = ContinuousClock()
        let started = clock.now
        await #expect(throws: (any Error).self) {
            let id = try await session.open(
                .aggregate([["$match": ["$expr": ["$function": slowFunction]]]]), in: namespace, maxTimeMS: 200)
            _ = try await session.next(id, max: 100)
        }
        #expect(clock.now - started < .seconds(10))
        await session.finish()
        await drop()
    }

    @Test("cancelling a read kills it on the server", .spec("QRY-10"), .timeLimit(.minutes(3)))
    func cancellation() async throws {
        let (client, namespace, drop) = try await seeded(count: 50)
        let session = client.cursorSession()
        let clock = ContinuousClock()
        let started = clock.now
        let read = Task {
            let id = try await session.open(
                .aggregate([["$match": ["$expr": ["$function": slowFunction]]]]), in: namespace, maxTimeMS: 60_000)
            return try await session.next(id, max: 100)
        }
        // Wait until the server is running it, then cancel.
        let pool = try await MongoPool.open(uri: try await TestCluster.shared().uri)
        while try await running(namespace, pool: pool) == 0 { await Task.yield() }
        read.cancel()
        await #expect(throws: (any Error).self) { _ = try await read.value }
        #expect(clock.now - started < .seconds(30))
        while try await running(namespace, pool: pool) > 0 { await Task.yield() }
        await session.finish()
        await pool.close()
        await drop()
    }

    @Test(
        "disconnecting while a script's cursor and an export are open ends both without touching the closed pool",
        .spec("QRY-10", "IO-01"), .timeLimit(.minutes(3)))
    func disconnectWhileReading() async throws {
        let (client, namespace, drop) = try await seeded(count: 50)
        let session = client.cursorSession()
        let cursor = try await session.open(
            .find(FindQuery(filter: [:], sort: ["n": 1])), in: namespace, maxTimeMS: 10_000)
        #expect(try await session.next(cursor, max: 10).documents.count == 10)
        var batches = 0
        await #expect(throws: CancellationError.self) {
            _ = try await client.stream(.find(FindQuery(filter: [:], limit: 0)), in: namespace, batchSize: 10) { _ in
                batches += 1
                if batches == 1 { await client.close() }  // Disconnect mid-export
            }
        }
        #expect(batches == 1)
        await #expect(throws: CancellationError.self) { _ = try await session.next(cursor, max: 10) }
        await #expect(throws: CancellationError.self) {
            _ = try await session.open(.find(FindQuery(filter: [:])), in: namespace, maxTimeMS: 1_000)
        }
        await session.finish()
        await drop()
    }

    @Test("a connection refuses more readers than it has clients for, until one finishes", .spec("QRY-10"))
    func readersAreCapped() async throws {
        let (client, namespace, drop) = try await seeded(count: 5)
        var sessions: [any CursorSession] = []
        var refusal: Problem?
        for _ in 0..<10 {
            let session = client.cursorSession()
            do {
                _ = try await session.open(.find(FindQuery(filter: [:])), in: namespace, maxTimeMS: 10_000)
                sessions.append(session)
            } catch let problem as Problem {
                refusal = problem
                break
            }
        }
        #expect(sessions.count == 5)
        #expect(refusal?.message.contains("exports or scripts are already reading") == true)
        await sessions[0].finish()
        let next = client.cursorSession()
        _ = try await next.open(.find(FindQuery(filter: [:])), in: namespace, maxTimeMS: 10_000)
        await next.finish()
        for session in sessions { await session.finish() }
        await drop()
    }

    /// Each document takes 50 ms on the server.
    private var slowFunction: BSONValue {
        ["body": "function() { sleep(50); return true; }", "args": .array(BSONDocument(array: [])), "lang": "js"]
    }

    private func running(_ namespace: MongoNamespace, pool: MongoPool) async throws -> Int {
        let reply = try await pool.command(
            ["currentOp": 1, "ns": .string(namespace.description), "command.comment": ["$regex": "^tallhorn:script"]],
            database: "admin")
        guard case .array(let ops)? = reply["inprog"] else { return 0 }
        return ops.count
    }

    private func seeded(count: Int) async throws -> (any DatabaseClient, MongoNamespace, () async -> Void) {
        let cluster = try await TestCluster.shared()
        let client = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "Test", uri: cluster.uri))
        let namespace = MongoNamespace(database: TestCluster.uniqueDatabaseName(), collection: "items")
        _ = try await client.insert((0..<count).map { ["n": .int32(Int32($0))] }, into: namespace)
        let drop = {
            if let pool = try? await MongoPool.open(uri: cluster.uri) {
                _ = try? await pool.command(["dropDatabase": 1], database: namespace.database)
                await pool.close()
            }
            await client.close()
        }
        return (client, namespace, drop)
    }
}
