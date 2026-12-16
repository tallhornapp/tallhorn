import BSONCore
import BisonDomain
import BisonScript
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

@testable import BisonFeatures

// What a script run asks before it writes (QRY-10): the first write of each kind to each collection, every TTL index,
// and every write on production; and what a cancel during a write says.

private func builder(
    environment: ConnectionEnvironment = .none, connector: any DatabaseConnector = InMemoryDatabaseConnector()
) async -> (QueryBuilderModel, WorkspaceModel) {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h", environment: environment)
    let workspace = WorkspaceModel(connections: [profile], connector: connector)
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

/// Confirms every write the run asks about (typing the name where asked) and returns what each confirmation said.
private func confirmAll(_ builder: QueryBuilderModel) async throws -> [ConfirmationSummary] {
    var asked: [ConfirmationSummary] = []
    while let pending = try await nextPending(builder) {
        asked.append(pending.summary)
        await builder.scriptGate?.confirm(typed: pending.requiredTyping)
    }
    return asked
}

private let orders = MongoNamespace(database: "qa_shop", collection: "orders")

@Test(
    "an approved insert doesn't let a script replace documents unasked", .spec("QRY-10"), .timeLimit(.minutes(3)))
func approvedInsertDoesntCoverReplacements() async throws {
    let (builder, workspace) = await builder()
    builder.text = """
        db.orders.insertOne({ tmp: 1 });
        db.orders.find({}).forEach(d => db.orders.replaceOne({ _id: d._id }, {}));
        print('done');
        """
    builder.run()
    let insert = try #require(await nextPending(builder))
    #expect(insert.summary.title == "Insert 1 document")
    await builder.scriptGate?.confirm()
    let replace = try #require(await nextPending(builder))
    #expect(replace.summary.title.hasPrefix("Replace") && replace.summary.namespace == orders)
    builder.scriptGate?.cancel()
    #expect(try await nextPending(builder) == nil)
    try await waitWhile { builder.isRunning }
    #expect(builder.scriptOutcome == .failed && !builder.console.contains { $0.text == "done" })
    let client = try #require(workspace.client(for: builder.target.connectionID!))
    #expect(try await client.count(["status": ["$exists": true]], in: orders, maxTimeMS: 1_000) == 240)
}

@Test(
    "after an approved insert, deletes, bulk updates and index drops still ask, with their counts", .spec("QRY-10"),
    .timeLimit(.minutes(3)))
func otherKindsStillAsk() async throws {
    let (builder, _) = await builder()
    builder.text = """
        db.orders.insertOne({ n: 1 });
        db.orders.createIndex({ n: 1 });
        db.orders.deleteMany({ status: "failed" });
        db.orders.updateMany({ status: "paid" }, { $set: { checked: true } });
        db.orders.dropIndex("n_1");
        db.orders.insertOne({ n: 2 });
        print('done');
        """
    builder.run()
    let asked = try await confirmAll(builder)
    #expect(
        asked.map(\.title) == [
            "Insert 1 document", "Create index", "Delete 48 documents", "Update 48 documents", "Drop index n_1",
        ])
    #expect(asked.map(\.affectedCount) == [1, nil, 48, 48, nil])
    #expect(builder.console.contains { $0.text == "done" })
}

@Test(
    "the same collection name in another database is another collection, and asks", .spec("QRY-10"),
    .timeLimit(.minutes(3)))
func otherDatabaseAsks() async throws {
    let (builder, _) = await builder()
    builder.text = """
        db.orders.insertOne({});
        db.getSiblingDB("other").orders.insertOne({});
        db.getSiblingDB("other").orders.insertOne({});
        print('done');
        """
    builder.run()
    let asked = try await confirmAll(builder)
    #expect(asked.map(\.namespace) == [orders, MongoNamespace(database: "other", collection: "orders")])
    #expect(builder.console.contains { $0.text == "done" })
}

@Test(
    "on production every write asks, whatever was asked before", .spec("QRY-10"), .timeLimit(.minutes(3)),
    arguments: [ConnectionEnvironment.production, .none])
func productionAsksEveryWrite(environment: ConnectionEnvironment) async throws {
    let (builder, _) = await builder(environment: environment)
    builder.text = """
        db.orders.insertOne({ n: 1 });
        db.orders.updateOne({ n: 1 }, { $set: { m: 1 } });
        db.orders.replaceOne({ n: 1 }, { n: 1, replaced: true });
        db.orders.createIndex({ n: 1 });
        db.orders.insertOne({ n: 2 });
        print('done');
        """
    builder.run()
    let asked = try await confirmAll(builder).map(\.title)
    let firstOfEachKind = ["Insert 1 document", "Update 1 document", "Replace 1 document", "Create index"]
    // Elsewhere the second insert runs unasked: an insert into orders was already approved.
    #expect(asked == (environment == .production ? firstOfEachKind + ["Insert 1 document"] : firstOfEachKind))
    #expect(builder.console.contains { $0.text == "done" })
}

@Test("a TTL index asks even after an index on its collection was approved", .spec("QRY-10"), .timeLimit(.minutes(3)))
func expiringIndexAlwaysAsks() async throws {
    let (builder, _) = await builder()
    builder.text = """
        db.events.insertOne({ createdAt: new Date() });
        db.events.createIndex({ kind: 1 });
        db.events.createIndex({ createdAt: 1 }, { expireAfterSeconds: 0 });
        print('done');
        """
    builder.run()
    let asked = try await confirmAll(builder)
    #expect(asked.map(\.title) == ["Insert 1 document", "Create index", "Create index"])
    #expect(asked.last?.operationText.contains("expireAfterSeconds") == true)
    #expect(builder.console.contains { $0.text == "done" })
}

@Test("a failed insertMany says in the console how many documents went in", .spec("QRY-10"), .timeLimit(.minutes(3)))
func failedInsertManyInTheConsole() async throws {
    let connector = ScriptedDatabaseConnector()
    let (builder, _) = await builder(connector: connector)
    connector.failWrites(
        with: Problem(
            title: "A document with this value already exists", message: "Another document has _id 1.",
            recoverySuggestion: "2 of 4 documents were inserted before this error."))
    builder.text = "db.t.insertMany([{ _id: 1 }, { _id: 2 }, { _id: 1 }, { _id: 3 }])"
    builder.run()
    _ = try await confirmAll(builder)
    try await waitWhile { builder.isRunning }
    #expect(builder.scriptOutcome == .failed)
    let error = try #require(builder.console.last { $0.kind == .error })
    #expect(error.text.hasSuffix("2 of 4 documents were inserted before this error."))
    #expect(builder.error?.message.contains("2 of 4 documents") == true)
}

// MARK: Cancelling during a write

@Test(
    "cancelling a script while its write is in flight says the write may have been applied", .spec("QRY-10"),
    .timeLimit(.minutes(3)))
func cancelDuringWriteSaysSo() async throws {
    let connector = ScriptedDatabaseConnector()
    defer { connector.releaseInsert() }
    let (builder, _) = await builder(connector: connector)
    connector.holdNextInsert()
    builder.text = "db.orders.insertOne({ held: 1 });\nprint('after')"
    builder.run()
    _ = try #require(await nextPending(builder))
    await builder.scriptGate?.confirm()
    try await waitWhile { !connector.isHoldingInsert }
    builder.cancel()
    #expect(builder.status == "Script cancelled during a write, which may have been applied")
    let warning = try #require(builder.console.first { $0.kind == .warning && $0.text.contains("qa_shop.orders") })
    #expect(warning.text.contains("may still have been applied"))
    #expect(builder.console.last?.text == "Cancelled.")
    await builder.runsFinished()
    #expect(builder.status == "Script cancelled during a write, which may have been applied")
    #expect(builder.console.filter { $0.text == "Cancelled." }.count == 1)
    // The write still lands, as one already on the server would; the script itself stopped.
    connector.releaseInsert()
    try await waitWhile { !connector.documents(in: orders).contains { $0["held"] == 1 } }
    #expect(!builder.console.contains { $0.text == "after" })

    // A plain cancel says only that.
    builder.text = "while (true) { db.users.findOne({}) }"
    builder.run()
    try await waitWhile { !builder.console.contains { $0.text.contains("qa_shop.users") } }
    builder.cancel()
    #expect(builder.status == "Script cancelled")
}

@Test(
    "a run that replaces a script during its write starts its console with the warning", .spec("QRY-10"),
    .timeLimit(.minutes(3)))
func replacedRunCarriesTheWarning() async throws {
    let connector = ScriptedDatabaseConnector()
    defer { connector.releaseInsert() }
    let (builder, _) = await builder(connector: connector)
    connector.holdNextInsert()
    builder.text = "db.orders.insertOne({ held: 1 })"
    builder.run()
    _ = try #require(await nextPending(builder))
    await builder.scriptGate?.confirm()
    try await waitWhile { !connector.isHoldingInsert }

    builder.text = "print('second')"
    await builder.runAndWait()
    let first = try #require(builder.console.first)
    #expect(first.kind == .warning)
    #expect(first.text.hasPrefix("Previous run: The script was cancelled while a write to qa_shop.orders"))
    #expect(builder.console.contains { $0.text == "second" })
    #expect(builder.status.hasPrefix("Script finished"))

    // Said once: the run after that doesn't repeat it.
    await builder.runAndWait()
    #expect(!builder.console.contains { $0.text.hasPrefix("Previous run:") })
}
