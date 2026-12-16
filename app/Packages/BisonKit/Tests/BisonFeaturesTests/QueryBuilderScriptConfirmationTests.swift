import BSONCore
import BisonDomain
import BisonScript
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

@testable import BisonFeatures

// Which writes a script run asks about (QRY-10): declining stops the run, and only approved writes count as asked.

private func builder() async -> (QueryBuilderModel, WorkspaceModel) {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h")
    let workspace = WorkspaceModel(connections: [profile], connector: InMemoryDatabaseConnector())
    let builder = QueryBuilderModel(workspace: workspace, store: InMemorySavedQueries(), abandonedRuns: { 0 })
    builder.target = QueryBuilderModel.Target(connectionID: profile.id, database: "qa_shop")
    await builder.loadTargetLists()
    return (builder, workspace)
}

/// Waits for the next confirmation the run asks for, or nil when the run ends without asking.
private func nextPending(_ builder: QueryBuilderModel) async throws -> PendingWrite? {
    try await waitWhile { builder.scriptGate?.pending == nil && builder.isRunning }
    return builder.scriptGate?.pending
}

@Test(
    "declining a script's write stops it even when the script catches the refusal", .spec("QRY-10"),
    .timeLimit(.minutes(3)))
func declinedScriptWriteStopsTheRun() async throws {
    let (builder, workspace) = await builder()
    builder.text = """
        for (const n of [1, 2, 3]) { try { db.users.insertOne({ n }); } catch (e) {} }
        print('after');
        """
    builder.run()
    let pending = try #require(await nextPending(builder))
    #expect(pending.summary.namespace?.collection == "users")
    builder.scriptGate?.cancel()
    // No second sheet: the other inserts never run, silently or otherwise.
    #expect(try await nextPending(builder) == nil)
    try await waitWhile { builder.isRunning }
    #expect(builder.scriptOutcome == .failed)
    #expect(!builder.console.contains { $0.text == "after" })
    let client = try #require(workspace.client(for: builder.target.connectionID!))
    let inserted = try await client.count(
        ["n": ["$exists": true]], in: MongoNamespace(database: "qa_shop", collection: "users"), maxTimeMS: 1_000)
    #expect(inserted == 0)
}

@Test(
    "a confirmed $out counts as a pipeline write to its target only: inserts there and where it reads still ask",
    .spec("QRY-10"), .timeLimit(.minutes(3)))
func writePipelineAsksAboutItsTarget() async throws {
    let (builder, _) = await builder()
    builder.text = """
        db.orders.aggregate([{ $match: { status: 'paid' } }, { $out: 'paid_copy' }]);
        db.paid_copy.insertOne({ n: 1 });
        db.paid_copy.insertOne({ n: 2 });
        db.orders.insertOne({ n: 3 });
        print('done');
        """
    builder.run()
    var asked: [String] = []
    while let pending = try await nextPending(builder) {
        asked.append(pending.summary.namespace?.collection ?? "")
        await builder.scriptGate?.confirm()
    }
    // The pipeline asks (shown on the collection it reads); the first insert into paid_copy is another kind of write,
    // so it asks too, and the second doesn't; orders asks for its insert.
    #expect(asked == ["orders", "paid_copy", "orders"])
    #expect(builder.console.contains { $0.text == "done" })
}

@Test(
    "collections whose names differ only in Unicode normalization are each asked about", .spec("QRY-10"),
    .timeLimit(.minutes(3)))
func normalizationVariantsAskSeparately() async throws {
    let (builder, _) = await builder()
    // "café" composed (NFC) and decomposed (NFD): equal as Swift strings, two collections on the server.
    builder.text = #"""
        db.getCollection("café").insertOne({ n: 1 });
        db.getCollection("café").insertOne({ n: 2 });
        db.getCollection("café").insertOne({ n: 3 });
        print('done');
        """#
    builder.run()
    var asked = 0
    while try await nextPending(builder) != nil {
        asked += 1
        await builder.scriptGate?.confirm()
    }
    #expect(asked == 2)
    #expect(builder.console.contains { $0.text == "done" })
}

@Test("what a script write counts as asked: its kind and the collection it writes", .spec("QRY-10"))
func writtenCollections() {
    typealias Key = AskedWrites.Key
    let orders = MongoNamespace(database: "qa_shop", collection: "orders")
    func ns(_ database: String, _ collection: String) -> MongoNamespace {
        MongoNamespace(database: database, collection: collection)
    }
    #expect(AskedWrites.keys(for: .insert(orders, documents: [[:]])) == [Key(orders, .insert)])
    #expect(
        AskedWrites.keys(for: .update(orders, filter: [:], update: .document(["$set": ["a": 1]]), multi: false))
            == [Key(orders, .update)])
    #expect(
        AskedWrites.keys(for: .update(orders, filter: [:], update: .document(["$set": ["a": 1]]), multi: true))
            == [Key(orders, .update)])
    #expect(AskedWrites.keys(for: .replace(orders, filter: [:], replacement: [:])) == [Key(orders, .replace)])
    #expect(AskedWrites.keys(for: .delete(orders, filter: [:], multi: true)) == [Key(orders, .delete)])
    #expect(AskedWrites.keys(for: .createIndex(orders, keys: ["a": 1])) == [Key(orders, .createIndex)])
    #expect(AskedWrites.keys(for: .dropIndex(orders, name: "a_1")) == [Key(orders, .dropIndex)])
    #expect(
        AskedWrites.keys(for: .aggregate(orders, pipeline: [["$out": "copy"]], writeStagesAllowed: true))
            == [Key(ns("qa_shop", "copy"), .aggregateWrite)])
    #expect(
        AskedWrites.keys(
            for: .aggregate(
                orders, pipeline: [["$merge": ["into": ["db": "other", "coll": "totals"]]]], writeStagesAllowed: true))
            == [Key(ns("other", "totals"), .aggregateWrite)])
    // Canonically equivalent names are two collections on the server, so two entries.
    let composed = ns("qa_shop", "caf\u{e9}")
    let decomposed = ns("qa_shop", "cafe\u{301}")
    #expect(Key(composed, .insert) != Key(decomposed, .insert))
    // Database and collection stay apart: "a.b" + "c" isn't "a" + "b.c".
    #expect(Key(ns("a.b", "c"), .insert) != Key(ns("a", "b.c"), .insert))
    // A target the pipeline doesn't name clearly, or a write scripts don't make, is never counted: it always asks.
    #expect(
        AskedWrites.keys(for: .aggregate(orders, pipeline: [["$out": ["db": "x"]]], writeStagesAllowed: true)) == nil)
    #expect(AskedWrites.keys(for: .aggregate(orders, pipeline: [["$match": ["a": 1]]])) == nil)
    #expect(AskedWrites.keys(for: .dropCollection(orders)) == nil)
    #expect(AskedWrites.keys(for: .dropDatabase("qa_shop")) == nil)
}

@Test("each kind of write to each collection asks once; a TTL index always asks", .spec("QRY-10"))
func askedWritesRemembersKinds() {
    let orders = MongoNamespace(database: "qa_shop", collection: "orders")
    let asked = AskedWrites()
    let insert = DatabaseOperation.insert(orders, documents: [["a": 1]])
    let replace = DatabaseOperation.replace(orders, filter: ["_id": 1], replacement: [:])
    #expect(asked.mustAsk(insert) && asked.mustAsk(replace))
    asked.approved(insert)
    #expect(!asked.mustAsk(insert))
    #expect(asked.mustAsk(replace))
    #expect(asked.mustAsk(.insert(MongoNamespace(database: "other", collection: "orders"), documents: [[:]])))

    let index = DatabaseOperation.createIndex(orders, keys: ["a": 1], options: [:])
    let ttl = DatabaseOperation.createIndex(orders, keys: ["createdAt": 1], options: ["expireAfterSeconds": 0])
    asked.approved(index)
    asked.approved(ttl)
    #expect(!asked.mustAsk(index))
    #expect(asked.mustAsk(ttl))
    #expect(AskedWrites.createsExpiringIndex(ttl) && !AskedWrites.createsExpiringIndex(index))
    #expect(!AskedWrites.createsExpiringIndex(.createIndex(orders, keys: ["a": 1])))
    #expect(!AskedWrites.createsExpiringIndex(insert))
    // Writes it can't key always ask, approved or not.
    let drop = DatabaseOperation.dropCollection(orders)
    asked.approved(drop)
    #expect(asked.mustAsk(drop))
}
