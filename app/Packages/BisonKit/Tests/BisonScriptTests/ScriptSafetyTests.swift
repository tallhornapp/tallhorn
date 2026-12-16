import BSONCore
import BisonDomain
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Synchronization
import Testing

@testable import BisonScript

// What a script can't get past the confirmation (QRY-10): writes Bison can't check, names that aren't what they look
// like, values that change between reads, refusals hidden in getters, and cancels while a write is in flight.

private func recordingHarness() async throws -> (Harness, RecordingClient) {
    try await recordingHarness(beforeInsert: { _ in })
}

/// (An overload, not a default argument: an async function's default closure crashed the Swift 6.3 runtime.)
private func recordingHarness(
    beforeInsert: @escaping @Sendable ([BSONDocument]) async throws -> Void
) async throws -> (Harness, RecordingClient) {
    let base = try await InMemoryDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let client = RecordingClient(base, beforeInsert: beforeInsert)
    return (Harness(client: client), client)
}

private let orders = MongoNamespace(database: "qa_shop", collection: "orders")

/// Nothing reached the client: no write, count, cursor or other call (every call records its time limit).
private func nothingSent(_ client: RecordingClient) -> Bool {
    client.calls.withLock { calls in
        calls.writes.isEmpty && calls.counts.isEmpty && calls.opened.isEmpty && calls.aggregates.isEmpty
            && calls.timeLimits.isEmpty
    }
}

// MARK: Operations Bison can't check

@Test(
    "writes Tallhorn can't check are refused before anything is asked or sent", .spec("QRY-10"),
    arguments: [
        #"db.orders.findOneAndUpdate({ status: "paid" }, { $set: { x: 1 } })"#,
        #"db.orders.findOneAndDelete({ status: "paid" })"#,
        #"db.orders.findOneAndReplace({ status: "paid" }, { x: 1 })"#,
        #"db.orders.findAndModify({ query: { status: "paid" }, remove: true })"#,
        #"db.orders.bulkWrite([{ deleteMany: { filter: {} } }])"#,
        #"db.orders.update({}, { $set: { x: 1 } }, { multi: true })"#,
        #"db.orders.remove({})"#,
        #"db.orders.save({ _id: 1, x: 1 })"#,
        #"db.orders.renameCollection("orders_old")"#,
        #"db.orders.drop()"#,
        #"db.dropDatabase()"#,
        #"db.getSiblingDB("qa_types").dropDatabase()"#,
        #"db.runCommand({ delete: "orders", deletes: [{ q: {}, limit: 0 }] })"#,
        #"db.adminCommand({ dropDatabase: 1 })"#,
        #"Mongo().getDB("qa_shop").orders.deleteMany({})"#,
        #"new Mongo("mongodb://elsewhere").getDB("qa_shop").orders.deleteMany({})"#,
        #"db.orders.updateOne({ status: "paid" }, { $set: { x: 1 } }, { upsert: true })"#,
        #"db.orders.updateMany({ status: "paid" }, { $set: { x: 1 } }, { upsert: true })"#,
        #"db.orders.replaceOne({ status: "paid" }, { x: 1 }, { upsert: true })"#,
    ])
func uncheckableWritesAreRefused(script: String) async throws {
    let (harness, client) = try await recordingHarness()
    let error = await #expect(throws: ScriptError.self) { _ = try await harness.run(script) }
    #expect(error?.line == 1, "\(script): \(error?.message ?? "")")
    #expect(harness.asked.withLock { $0 } == 0)
    #expect(nothingSent(client), "\(script)")
    #expect(try await client.base.count([:], in: orders, maxTimeMS: 1_000) == 240)
}

// MARK: One read of what the script passes

@Test(
    "a filter whose getter changes is confirmed, counted and sent with the same bytes", .spec("QRY-10"),
    arguments: [
        "db.orders.deleteMany(filter)",
        "db.orders.updateMany(filter, { $set: { flagged: true } })",
    ])
func filterIsReadOnce(write: String) async throws {
    let (harness, client) = try await recordingHarness()
    let result = try await harness.run(
        """
        let reads = 0;
        const filter = { get status() { reads += 1; return reads === 1 ? "failed" : "paid"; } };
        \(write);
        reads
        """)
    #expect(result == .value(.int32(1)))
    let expected: BSONDocument = ["status": "failed"]
    let confirmed = harness.confirmed.withLock { $0 }
    let confirmedFilter: BSONDocument? =
        switch confirmed.first {
        case .delete(_, let filter, true)?: filter
        case .update(_, let filter, _, true, _)?: filter
        default: nil
        }
    #expect(confirmed.count == 1)
    #expect(confirmedFilter?.bytes == expected.bytes)
    // Counted with the same filter, and the count is what the confirmation showed.
    let counted = client.calls.withLock { $0.counts.map(\.filter) }
    #expect(counted.map(\.bytes) == [expected.bytes])
    #expect(harness.affectedCounts.withLock { $0 } == [48])
    // Sent with the same filter: the paid orders are untouched.
    #expect(client.calls.withLock { $0.writeFilters.map(\.bytes) } == [expected.bytes])
    #expect(try await client.base.count(["status": "paid"], in: orders, maxTimeMS: 1_000) == 48)
    #expect(try await client.base.count(["flagged": true, "status": "paid"], in: orders, maxTimeMS: 1_000) == 0)
}

// MARK: Names (a null character would end a name early in the driver)

@Test(
    "names that can't be what they look like are refused before anything is asked or sent", .spec("QRY-10"),
    arguments: [
        (#"db.getSiblingDB("prod\u0000_sandbox").users.deleteMany({})"#, "database"),
        (#"db.getSiblingDB("prod\u0000_sandbox").users.insertOne({ a: 1 })"#, "database"),
        (#"db.getSiblingDB("prod\u0000_sandbox").users.updateOne({}, { $set: { a: 1 } })"#, "database"),
        (#"db.getSiblingDB("prod\u0000_sandbox").users.find({}).toArray()"#, "database"),
        (#"db.getSiblingDB("prod\u0000_sandbox").getCollectionNames()"#, "database"),
        (#"db.getSiblingDB("prod\u0000_sandbox").stats()"#, "database"),
        // A trailing cursor never reaches Results either.
        (#"const x = 1;\#ndb.getSiblingDB("prod\u0000_sandbox").users.find({})"#, "database"),
        (#"db.getCollection("users\u0000_archive").deleteMany({})"#, "collection"),
        (#"db.getCollection("users\u0000").createIndex({ a: 1 })"#, "collection"),
        (#"db.getCollection("").insertOne({ a: 1 })"#, "collection"),
        (#"db.getSiblingDB("").users.insertOne({ a: 1 })"#, "database"),
        (#"db.getSiblingDB("a.b").users.insertOne({ a: 1 })"#, "database"),
        (#"db.getSiblingDB("a b").users.insertOne({ a: 1 })"#, "database"),
        (#"db.getSiblingDB("a/b").users.insertOne({ a: 1 })"#, "database"),
        (#"db.getSiblingDB("a\\b").users.insertOne({ a: 1 })"#, "database"),
        (#"db.getSiblingDB('a"b').users.insertOne({ a: 1 })"#, "database"),
        (#"db.getSiblingDB("a$b").users.insertOne({ a: 1 })"#, "database"),
        // A pipeline's write target is checked too, before it's confirmed.
        (#"db.orders.aggregate([{ $merge: { into: { db: "prod\u0000_sandbox", coll: "c" } } }])"#, "database"),
        (#"db.orders.aggregate([{ $out: { db: "qa_shop", coll: "c\u0000d" } }])"#, "collection"),
    ])
func invalidNamesAreRefused(script: String, kind: String) async throws {
    let (harness, client) = try await recordingHarness()
    let error = await #expect(throws: ScriptError.self) { _ = try await harness.run(script) }
    #expect(error?.message.contains("isn't a valid \(kind) name") == true, "\(script): \(error?.message ?? "")")
    #expect(harness.asked.withLock { $0 } == 0)
    #expect(nothingSent(client), "\(script)")
}

// MARK: Filters (a write matches what its filter says, or doesn't run)

@Test(
    "a write whose filter isn't a document is refused, never run on every document", .spec("QRY-10"),
    arguments: [
        #"db.orders.deleteMany(ObjectId("507f1f77bcf86cd799439011"))"#,
        #"db.orders.deleteMany()"#,
        #"db.orders.deleteMany(null)"#,
        #"db.orders.deleteOne("paid")"#,
        #"db.orders.deleteOne(42)"#,
        #"db.orders.deleteMany([{ status: "paid" }])"#,
        #"db.orders.deleteMany(new Date())"#,
        #"db.orders.updateMany(ObjectId("507f1f77bcf86cd799439011"), { $set: { x: 1 } })"#,
        #"db.orders.updateOne(undefined, { $set: { x: 1 } })"#,
        #"db.orders.replaceOne(ObjectId("507f1f77bcf86cd799439011"), { x: 1 })"#,
    ])
func nonDocumentWriteFiltersAreRefused(script: String) async throws {
    let (harness, client) = try await recordingHarness()
    let error = await #expect(throws: ScriptError.self) { _ = try await harness.run(script) }
    #expect(error?.message.contains("expects a filter document") == true, "\(script): \(error?.message ?? "")")
    #expect(harness.asked.withLock { $0 } == 0)
    #expect(nothingSent(client), "\(script)")
}

@Test(
    "a write filter with an undefined value is refused instead of losing that condition", .spec("QRY-10"),
    arguments: [
        (#"const row = {}; db.orders.deleteMany({ userId: row.userId })"#, "userId"),
        (#"const row = {}; db.orders.updateOne({ status: "paid", _id: row.id }, { $set: { x: 1 } })"#, "_id"),
        (#"const row = {}; db.orders.replaceOne({ _id: row.id }, { x: 1 })"#, "_id"),
        (#"const row = {}; db.orders.deleteOne({ customer: { id: row.id } })"#, "customer.id"),
        (#"const row = {}; db.orders.deleteMany({ $or: [{ a: 1 }, { b: row.b }] })"#, "$or.1.b"),
        (
            #"const row = {}; db.orders.updateMany({ status: { $in: ["paid", row.status] } }, { $set: { x: 1 } })"#,
            "status.$in.1"
        ),
    ])
func undefinedInWriteFiltersIsRefused(script: String, path: String) async throws {
    let (harness, client) = try await recordingHarness()
    let error = await #expect(throws: ScriptError.self) { _ = try await harness.run(script) }
    #expect(
        error?.message.contains("the filter's \"\(path)\" is undefined") == true, "\(script): \(error?.message ?? "")")
    #expect(harness.asked.withLock { $0 } == 0)
    #expect(nothingSent(client), "\(script)")
}

@Test("a write still takes {} and BSON values in its filter", .spec("QRY-10"))
func documentWriteFiltersStillRun() async throws {
    let (harness, client) = try await recordingHarness()
    _ = try await harness.run(
        #"db.orders.deleteOne({ _id: ObjectId("507f1f77bcf86cd799439011"), at: new Date(0), tag: /a/, n: null })"#)
    _ = try await harness.run("db.orders.deleteMany({})")
    #expect(client.calls.withLock { $0.writeFilters.count } == 2)
    #expect(client.calls.withLock { $0.writeFilters.last?.isEmpty } == true)
}

@Test("the host refuses a write without a filter document, whatever the prelude sent", .spec("QRY-10"))
func hostRefusesAMissingFilter() throws {
    #expect(throws: ScriptError.self) { try ScriptSession.writeFilter(["filter": .string("x")]) }
    #expect(throws: ScriptError.self) { try ScriptSession.writeFilter([:]) }
    #expect(try ScriptSession.writeFilter(["filter": .document(["a": 1])]) == ["a": 1])
}

@Test("a refused name shows its null character instead of hiding it", .spec("QRY-10"))
func refusedNameShowsTheNull() throws {
    let error = #expect(throws: ScriptError.self) {
        try ScriptSession.check(MongoNamespace(database: "prod\u{0}_sandbox", collection: "users"))
    }
    #expect(error?.message.hasPrefix(#""prod\u0000_sandbox" isn't a valid database name"#) == true)
}

@Test("collection names with dots, spaces and accents are written where they say", .spec("QRY-10"))
func ordinaryNamesStillWork() async throws {
    let (harness, client) = try await recordingHarness()
    _ = try await harness.run(
        """
        db.getCollection("with space.and.dots").insertOne({ a: 1 });
        db.getSiblingDB("other_db-2").getCollection("café").insertOne({ a: 2 });
        """)
    #expect(harness.asked.withLock { $0 } == 2)
    #expect(client.calls.withLock { $0.writes } == ["insert", "insert"])
    let spaced = MongoNamespace(database: "qa_shop", collection: "with space.and.dots")
    #expect(try await client.base.count([:], in: spaced, maxTimeMS: 1_000) == 1)
    let other = MongoNamespace(database: "other_db-2", collection: "café")
    #expect(try await client.base.count([:], in: other, maxTimeMS: 1_000) == 1)
}

// MARK: A failed insertMany

@Test("a failed insertMany says how many documents went in before the failure", .spec("QRY-10"))
func failedInsertManySaysHowMany() async throws {
    let problem = Problem(
        title: "A document with this value already exists", message: "Another document has _id 1.",
        recoverySuggestion: "Change the value. 2 of 4 documents were inserted before this error.")
    let (harness, _) = try await recordingHarness(beforeInsert: { _ in throw problem })
    let script = "db.t.insertMany([{ _id: 1 }, { _id: 2 }, { _id: 1 }, { _id: 3 }])"
    let error = await #expect(throws: ScriptError.self) { _ = try await harness.run(script) }
    #expect(
        error?.message
            == "A document with this value already exists: Another document has _id 1. Change the value. 2 of 4 documents were inserted before this error."
    )
    #expect(error?.line == 1)
    // A script that catches the error reads it too.
    _ = try await harness.run("try { \(script) } catch (e) { print(e.message) }")
    #expect(harness.output.last?.hasSuffix("2 of 4 documents were inserted before this error.") == true)
}

@Test("a problem reads as one line: title, message and what to do", .spec("QRY-10"))
func problemAsOneLine() {
    #expect(ScriptSession.message(for: Problem(title: "T", message: "M.")) == "T: M.")
    #expect(ScriptSession.message(for: Problem(title: "T", message: "M.", recoverySuggestion: "Do.")) == "T: M. Do.")
    #expect(ScriptSession.message(for: Problem(title: "T", message: "M.", recoverySuggestion: "")) == "T: M.")
    #expect(ScriptSession.message(for: Problem(title: "", message: "", recoverySuggestion: "Do.")) == "Do.")
}

// MARK: The final value's getters

@Test("a write declined while the script's final value is shown still fails the run", .spec("QRY-10"))
func declinedWriteInFinalValueFailsTheRun() async throws {
    let (harness, client) = try await recordingHarness()
    harness.refuse.withLock { $0 = ScriptError(message: "The write was cancelled, so the script stopped.") }
    let error = await #expect(throws: ScriptError.self) {
        _ = try await harness.run("const a = 1;\n({ get x() { db.orders.insertOne({}); return 1; } })")
    }
    #expect(error?.message == "The write was cancelled, so the script stopped.")
    #expect(error?.line == 2)
    #expect(harness.asked.withLock { $0 } == 1)
    #expect(client.calls.withLock { $0.writes.isEmpty })
}

@Test("a write allowed while the final value is shown runs, and the value shows", .spec("QRY-10"))
func allowedWriteInFinalValue() async throws {
    let (harness, client) = try await recordingHarness()
    let result = try await harness.run("({ get x() { db.orders.insertOne({ n: 1 }); return 1; } })")
    #expect(result == .value(.document(["x": .int32(1)])))
    #expect(client.calls.withLock { $0.writes } == ["insert"])
}

// MARK: Cancelling

@Test(
    "cancelling while a write is in flight warns that it may have been applied, and drops the thread's later lines",
    .spec("QRY-10"), .timeLimit(.minutes(3)))
func cancelDuringWriteWarns() async throws {
    let held = HeldWrite()
    defer { held.release() }
    let (harness, client) = try await recordingHarness(beforeInsert: { _ in await held.hold() })
    let task = Task { try await harness.run("db.orders.insertOne({ heldWrite: 1 });\nprint('after')") }
    try await waitWhile { held.count == 0 }
    task.cancel()
    await #expect(throws: CancellationError.self) { _ = try await task.value }

    let warning = try #require(harness.warnings.first)
    #expect(harness.warnings.count == 1)
    #expect(warning.contains("qa_shop.orders") && warning.contains("may still have been applied"))
    #expect(harness.interrupted.withLock { $0 } == [warning])

    // The write goes on, as one already on the server would, on the thread the run left behind.
    held.release()
    try await waitWhile { client.calls.withLock { $0.finished } < 2 }
    #expect(try await client.base.count(["heldWrite": 1], in: orders, maxTimeMS: 1_000) == 1)
    // Its "inserted" line, and anything after, would land in the next run's console: dropped.
    #expect(!harness.info.contains { $0.contains("inserted") })
    #expect(harness.output.isEmpty)
}

@Test("cancelling between writes doesn't warn about a write", .spec("QRY-10"), .timeLimit(.minutes(3)))
func cancelWithoutWriteDoesntWarn() async throws {
    let (harness, _) = try await recordingHarness()
    let task = Task {
        try await harness.run("db.orders.insertOne({ n: 1 });\nprint('wrote');\nwhile (true) { db.users.findOne({}) }")
    }
    try await waitWhile { harness.output.isEmpty }
    task.cancel()
    await #expect(throws: CancellationError.self) { _ = try await task.value }
    #expect(harness.warnings.isEmpty && harness.interrupted.withLock { $0.isEmpty })
}

@Test(
    "a pure-JavaScript loop cancelled at once never reaches the write after it", .spec("QRY-10"),
    .timeLimit(.minutes(3)))
func abandonedLoopNeverWrites() async throws {
    let (harness, client) = try await recordingHarness()
    let task = Task {
        try await harness.run("print('looping');\nfor (let i = 0; i < 5e8; i++) {}\ndb.x.insertOne({ after: 1 })")
    }
    try await waitWhile { harness.output.isEmpty }
    task.cancel()
    await #expect(throws: CancellationError.self) { _ = try await task.value }
    // The loop goes on on its own thread; when it ends, the run's session is finished a second time.
    try await waitWhile { client.calls.withLock { $0.finished } < 2 }
    #expect(harness.asked.withLock { $0 } == 0)
    #expect(client.calls.withLock { $0.writes.isEmpty && $0.timeLimits.isEmpty })
    let x = MongoNamespace(database: "qa_shop", collection: "x")
    #expect(try await client.base.count([:], in: x, maxTimeMS: 1_000) == 0)
}
