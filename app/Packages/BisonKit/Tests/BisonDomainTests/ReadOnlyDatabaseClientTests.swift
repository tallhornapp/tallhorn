import BSONCore
import BisonDomain
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

private let users = MongoNamespace(database: "qa_shop", collection: "users")

private func readOnly() async throws -> (ReadOnlyDatabaseClient, ScriptedDatabaseConnector) {
    let connector = ScriptedDatabaseConnector()
    let base = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    return (ReadOnlyDatabaseClient(base), connector)
}

/// Runs `body` and asserts it fails with the read-only refusal.
private func expectRefusal(
    _ body: () async throws -> Void, sourceLocation: SourceLocation = #_sourceLocation
) async {
    await #expect(throws: ReadOnlyDatabaseClient.refusal, sourceLocation: sourceLocation) { try await body() }
}

@Test("reads pass through to the wrapped client", .spec("CONN-17"))
func readOnlyForwardsReads() async throws {
    let (client, connector) = try await readOnly()

    let databases = try await client.listDatabases()
    #expect(databases.map(\.name).contains("qa_shop"))
    let collections = try await client.listCollections(in: "qa_shop")
    #expect(collections.map(\.name).contains("users"))

    let page = try await client.find(FindQuery(limit: 5), in: users)
    #expect(page.documents.count == 5)
    #expect(try await client.estimatedCount(of: users) == 120)
    #expect(try await client.count([:], in: users, maxTimeMS: 1_000) == 120)
    #expect(try await client.sample(3, in: users).count == 3)
    #expect(try await client.listIndexes(in: users).isEmpty == false)
    let explain = try await client.explain(.find(FindQuery()), in: users)
    #expect(explain.isEmpty == false)

    let calls = connector.calls
    #expect(calls.listDatabases == 1)
    #expect(calls.listCollections == ["qa_shop"])
    #expect(calls.finds.count == 1)
    #expect(calls.counts == [[:]])
    #expect(calls.samples == [.init(size: 3, namespace: users)])
    #expect(calls.listIndexes == 1)
    #expect(calls.explains == [.find(FindQuery())])
}

@Test("a read-only pipeline and stream run on the wrapped client", .spec("CONN-17"))
func readOnlyForwardsReadPipelines() async throws {
    let (client, connector) = try await readOnly()
    let pipeline: [BSONDocument] = [["$limit": .int32(2)]]

    let results = try await client.aggregate(pipeline, in: users, options: AggregateOptions())
    #expect(results.count == 2)

    var streamed = 0
    let total = try await client.stream(.aggregate(pipeline), in: users, batchSize: 10) { streamed += $0.count }
    #expect(total == 2)
    #expect(streamed == 2)
    let findTotal = try await client.stream(.find(FindQuery(limit: 0)), in: users, batchSize: 50) { _ in }
    #expect(findTotal == 120)

    #expect(connector.calls.aggregates == [pipeline])
    #expect(connector.calls.streams.count == 2)
}

@Test("every write is refused without reaching the wrapped client", .spec("CONN-17"))
func readOnlyRefusesWrites() async throws {
    let (client, connector) = try await readOnly()
    let filter: BSONDocument = ["_id": .int32(1)]

    await expectRefusal { _ = try await client.insert([["a": .int32(1)]], into: users) }
    await expectRefusal {
        _ = try await client.update(filter, with: ["$set": ["a": .int32(2)]], in: users, multi: false)
    }
    await expectRefusal { _ = try await client.replace(filter, with: ["a": .int32(3)], in: users) }
    await expectRefusal {
        _ = try await client.update(
            filter, pipeline: [["$replaceWith": ["$literal": ["a": .int32(3)]]]], in: users, maxTimeMS: 0)
    }
    await expectRefusal { _ = try await client.delete(filter, in: users, multi: true) }
    await expectRefusal { _ = try await client.createIndex(keys: ["a": .int32(1)], options: [:], in: users) }
    await expectRefusal { try await client.dropIndex(named: "a_1", in: users) }
    await expectRefusal { try await client.setIndexHidden(true, named: "a_1", in: users) }

    #expect(connector.calls.writes.isEmpty)
    #expect(connector.calls.indexWrites.isEmpty)
    #expect(connector.documents(in: users).count == 120)
}

@Test("pipelines with $out or $merge are refused before they run", .spec("CONN-17"))
func readOnlyRefusesWritePipelines() async throws {
    let (client, connector) = try await readOnly()
    let out: [BSONDocument] = [["$match": [:]], ["$out": .string("copy")]]
    let merge: [BSONDocument] = [["$merge": ["into": .string("copy")]]]

    await expectRefusal { _ = try await client.aggregate(out, in: users, options: AggregateOptions()) }
    await expectRefusal { _ = try await client.stream(.aggregate(merge), in: users, batchSize: 10) { _ in } }
    // executionStats runs the pipeline: explain refuses write stages too.
    await expectRefusal { _ = try await client.explain(.aggregate(out), in: users) }

    #expect(connector.calls.aggregates.isEmpty)
    #expect(connector.calls.streams.isEmpty)
    #expect(connector.calls.explains.isEmpty)
}

@Test("the refusal explains how to allow edits, and close reaches the wrapped client", .spec("CONN-17"))
func readOnlyRefusalAndClose() async throws {
    let (client, connector) = try await readOnly()
    #expect(ReadOnlyDatabaseClient.refusal.recoverySuggestion?.isEmpty == false)
    await client.close()
    #expect(connector.calls.close == 1)
}

@Test("script cursors, timed streams and stats pass reads through and refuse write stages", .spec("CONN-17", "QRY-10"))
func readOnlyScriptPaths() async throws {
    let (client, _) = try await readOnly()
    let session = client.cursorSession()
    let id = try await session.open(.find(FindQuery(filter: [:])), in: users, maxTimeMS: 1_000)
    let (documents, _) = try await session.next(id, max: 5)
    #expect(documents.count == 5)
    await session.close(id)
    let aggregate = try await session.open(.aggregate([["$limit": .int32(1)]]), in: users, maxTimeMS: 1_000)
    #expect(try await session.next(aggregate, max: 5).documents.count == 1)
    await expectRefusal {
        _ = try await session.open(.aggregate([["$out": "copy"]]), in: users, maxTimeMS: 1_000)
    }
    await session.finish()

    var streamed = 0
    let total = try await client.stream(.find(FindQuery(filter: [:])), in: users, batchSize: 50, maxTimeMS: 1_000) {
        streamed += $0.count
    }
    #expect(total == streamed && streamed > 0)
    await expectRefusal {
        _ = try await client.stream(.aggregate([["$merge": "copy"]]), in: users, batchSize: 50, maxTimeMS: 1_000) {
            _ in
        }
    }
    let stats = try await client.collectionStats(of: users, maxTimeMS: 1_000)
    #expect(try await stats == client.base.collectionStats(of: users, maxTimeMS: 1_000))
    let database = try await client.databaseStats("qa_shop", maxTimeMS: 1_000)
    #expect(try await database == client.base.databaseStats("qa_shop", maxTimeMS: 1_000))
}
