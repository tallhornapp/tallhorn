import BSONCore
import BisonDomain
import Foundation
import MongoCore
import MongoTestSupport
import SuiteCore
import SuiteTestSupport
import Testing

@testable import BisonDriver

/// The time limit a caller passes is the one the server enforces, for writes and explains too: there's no fixed
/// 60 s behind it that would stop a long `updateMany` half applied.
@Suite(.integrationOnly, .tags(.integration), .serialized)
struct LiveTimeLimitIntegrationTests {
    /// Each document costs the server 50 ms: 40 of them take about 2 s.
    private static let slow: BSONDocument = [
        "$expr": [
            "$function": [
                "body": "function() { sleep(50); return true; }", "args": .array(BSONDocument(array: [])),
                "lang": "js",
            ]
        ]
    ]

    @Test(
        "writes and explains stop at the caller's time limit, and a longer one lets them finish",
        .spec("EDT-03", "EDT-05", "EXP-01", "QRY-10"), .timeLimit(.minutes(3)))
    func writesAndExplainsFollowTheCallersLimit() async throws {
        let (client, namespace, drop) = try await seeded(count: 40)
        try await expectTimeLimit("The update was interrupted", "changed") {
            _ = try await client.update(
                Self.slow, with: ["$set": ["first": true]], in: namespace, multi: true, maxTimeMS: 300)
        }
        // It stopped before reaching every document: a write cut off at its limit is left partly applied.
        #expect(try await client.count(["first": true], in: namespace, maxTimeMS: 10_000) < 40)
        try await expectTimeLimit("The delete was interrupted", "deleted") {
            _ = try await client.delete(Self.slow, in: namespace, multi: true, maxTimeMS: 300)
        }
        #expect(try await client.count([:], in: namespace, maxTimeMS: 10_000) > 0)
        // An explain stopped at its limit still answers, with the error in its execution stats (as mongosh shows it).
        for target: ExplainTarget in [
            .find(FindQuery(filter: Self.slow, limit: 0)), .aggregate([["$match": .document(Self.slow)]]),
        ] {
            let stopped = try await client.explain(target, in: namespace, maxTimeMS: 300)
            #expect(stopped[path: "executionStats.executionSuccess"] == .bool(false), "\(target)")
            #expect(stopped[path: "executionStats.errorCode"].flatMap(LiveDatabaseClient.integer) == 50)
        }

        let remaining = try await client.count([:], in: namespace, maxTimeMS: 10_000)
        let result = try await client.update(
            Self.slow, with: ["$set": ["second": true]], in: namespace, multi: true, maxTimeMS: 600_000)
        #expect(result == WriteResult(matched: remaining, modified: remaining))
        let plan = try await client.explain(
            .find(FindQuery(filter: Self.slow, limit: 0)), in: namespace, maxTimeMS: 600_000)
        #expect(plan[path: "executionStats.executionSuccess"] == .bool(true))
        #expect(plan[path: "executionStats.nReturned"].flatMap(LiveDatabaseClient.integer) == remaining)
        await drop()
    }

    @Test(
        "a write's and an explain's time limit reach the server as the caller set it, past the old 60 s",
        .spec("EDT-03", "EXP-01", "QRY-10"), .timeLimit(.minutes(3)))
    func longLimitsReachTheServer() async throws {
        let (client, namespace, drop) = try await seeded(count: 40)
        let pool = try await MongoPool.open(uri: try await TestCluster.shared().uri)
        // Both run for about 2 s, so the server logs each as a slow operation with the command it received.
        _ = try await client.update(
            Self.slow, with: ["$set": ["done": true]], in: namespace, multi: true, maxTimeMS: 600_000)
        #expect(
            try await slowCommands(in: namespace.database, pool: pool).contains {
                $0.contains(#""update":"items""#) && $0.contains(#""maxTimeMS":600000"#)
            })
        _ = try await client.explain(.find(FindQuery(filter: Self.slow)), in: namespace, maxTimeMS: 600_000)
        #expect(
            try await slowCommands(in: namespace.database, pool: pool).contains {
                $0.contains(#""explain":{"find":"items""#) && $0.contains(#""maxTimeMS":600000},"verbosity""#)
            })
        await pool.close()
        await drop()
    }

    /// A write stopped at its limit says that it may have been partly applied (EDT-05), never "Narrow the filter".
    private func expectTimeLimit(_ title: String, _ verb: String, _ body: () async throws -> Void) async throws {
        let problem = await #expect(throws: Problem.self) { try await body() }
        #expect(problem?.title == title, "\(String(describing: problem))")
        #expect(problem?.message.hasPrefix("The server stopped it when it reached the time limit.") == true)
        #expect(problem?.message.hasSuffix("Some documents may already have been \(verb).") == true)
    }

    /// The server's recent "Slow query" log lines for commands on `database`.
    private func slowCommands(in database: String, pool: MongoPool) async throws -> [String] {
        let reply = try await pool.command(["getLog": "global"], database: "admin")
        guard case .array(let lines)? = reply["log"] else { return [] }
        return lines.values.compactMap(\.asString).filter {
            $0.contains(#""msg":"Slow query""#) && $0.contains(#""type":"command""#) && $0.contains(database)
        }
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
