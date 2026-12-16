import BSONCore
import BisonDomain
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Synchronization
import Testing

@testable import BisonScript

/// A script run against the in-memory sample catalog (qa_shop: users, orders…), recording console lines and writes.
final class Harness: Sendable {
    let client: any DatabaseClient
    let lines = Mutex<[(ConsoleEntry.Kind, String)]>([])
    let confirmed = Mutex<[DatabaseOperation]>([])
    let refuse = Mutex<ScriptError?>(nil)
    /// Every confirmation the run asked for, allowed or not.
    let asked = Mutex(0)
    /// The affected count each confirmation was asked with, in order.
    let affectedCounts = Mutex<[Int64?]>([])
    /// What the engine reported through `writeInterrupted`.
    let interrupted = Mutex<[String]>([])

    init() async throws {
        client = try await InMemoryDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    }

    init(client: any DatabaseClient) {
        self.client = client
    }

    var output: [String] { lines.withLock { $0.filter { $0.0 == .output }.map(\.1) } }
    var info: [String] { lines.withLock { $0.filter { $0.0 == .info }.map(\.1) } }
    var calls: [String] { lines.withLock { $0.filter { $0.0 == .call }.map(\.1) } }
    var warnings: [String] { lines.withLock { $0.filter { $0.0 == .warning }.map(\.1) } }

    func run(_ script: String, batchSize: Int = 1_000) async throws -> ScriptResult {
        var environment = ScriptEnvironment(
            client: client, database: "qa_shop", batchSize: batchSize,
            confirm: { [self] operation, affected in
                asked.withLock { $0 += 1 }
                affectedCounts.withLock { $0.append(affected) }
                if let error = refuse.withLock({ $0 }) { throw error }
                confirmed.withLock { $0.append(operation) }
            },
            log: { [self] kind, text in lines.withLock { $0.append((kind, text)) } })
        environment.writeInterrupted = { [self] warning in interrupted.withLock { $0.append(warning) } }
        return try await ScriptEngine.run(script, environment: environment)
    }
}

@Test("a script runs several statements, prints, and shows its last query", .spec("QRY-10"))
func multipleStatements() async throws {
    let harness = try await Harness()
    let result = try await harness.run(
        """
        const pro = db.users.find({ plan: "pro" }).toArray();
        print("pro users:", pro.length);
        db.orders.find({ status: "paid" }).sort({ createdAt: -1 }).limit(10);
        """)
    #expect(harness.output == ["pro users: 30"])
    guard case .query(.find(let collection, let parts), let namespace) = result else {
        Issue.record("\(result)")
        return
    }
    #expect(collection == "orders" && namespace == MongoNamespace(database: "qa_shop", collection: "orders"))
    #expect(parts.filter == ["status": "paid"] && parts.sort == ["createdAt": -1] && parts.limit == 10)
    #expect(harness.calls.first == #"qa_shop.users.find({ plan: "pro" })"#)
    #expect(harness.calls.contains("read 30 documents"))
}

@Test("values, loops and helpers work like mongosh", .spec("QRY-10"))
func valuesAndLoops() async throws {
    let harness = try await Harness()
    let result = try await harness.run(
        """
        let total = 0;
        db.orders.find({}).forEach(o => { total += o.items.length; });
        for (const u of db.users.find({ country: "DE" }).limit(2)) print(u.name);
        const statuses = db.orders.distinct("status");
        printjson({ total, statuses, first: db.users.findOne({}, { email: 1, _id: 0 }) });
        db.orders.countDocuments({ status: "refunded" })
        """)
    #expect(harness.output.count == 3)
    #expect(harness.output[0] == "User 1" && harness.output[1] == "User 9")
    #expect(harness.output[2].contains("statuses: [") && harness.output[2].contains(#""failed""#))
    #expect(result == .value(.int32(48)))
}

@Test("BSON types survive a round trip through JavaScript exactly", .spec("QRY-10"))
func typeFidelity() async throws {
    let harness = try await Harness()
    let result = try await harness.run(
        """
        const doc = {
          long: NumberLong("9223372036854775807"), dec: NumberDecimal("0.1000000000000000000000000000000001"),
          whole: Double(5), half: 5.5, int: 7, when: ISODate("2026-09-28T12:34:56.789Z"),
          id: ObjectId("0123456789abcdef01234567"), uuid: UUID("00112233-4455-6677-8899-aabbccddeeff"),
          bin: BinData(0, "AQID"), ts: Timestamp({ t: 1, i: 2 }), re: /a.c/i, min: MinKey(), max: MaxKey(),
          big: 10n, nested: { list: [1, "two", null] }
        };
        doc
        """)
    guard case .value(.document(let document)) = result else {
        Issue.record("\(result)")
        return
    }
    #expect(document["long"] == .int64(.max))
    #expect(document["dec"] == .decimal128(Decimal128("0.1000000000000000000000000000000001")!))
    #expect(document["whole"] == .double(5) && document["half"] == .double(5.5) && document["int"] == .int32(7))
    #expect(document["when"] == .date(1_790_598_896_789))
    #expect(document["id"] == .objectId(ObjectId(hex: "0123456789abcdef01234567")!))
    #expect(document["ts"] == .timestamp(BSONTimestamp(t: 1, i: 2)))
    #expect(document["re"] == .regex(BSONRegex(pattern: "a.c", options: "i")))
    #expect(document["min"] == .minKey && document["max"] == .maxKey && document["big"] == .int64(10))
    #expect(
        document.keys == [
            "long", "dec", "whole", "half", "int", "when", "id", "uuid", "bin", "ts", "re", "min", "max", "big",
            "nested",
        ])
}

@Test("documents read from the database keep Int64 and Decimal128 when written back", .spec("QRY-10"))
func readWriteFidelity() async throws {
    let harness = try await Harness()
    _ = try await harness.run(
        """
        const order = db.orders.findOne({});
        db.orders.insertOne({ copyOf: order._id, total: order.total, big: NumberLong("12345678901234") });
        """)
    let inserted = try await harness.client.find(
        FindQuery(filter: ["big": .int64(12_345_678_901_234)]),
        in: MongoNamespace(database: "qa_shop", collection: "orders"))
    let document = try #require(inserted.documents.first)
    if case .decimal128 = document["total"] {
    } else {
        Issue.record("total lost its type: \(String(describing: document["total"]))")
    }
    #expect(document["copyOf"].map { if case .objectId = $0 { true } else { false } } == true)
}

@Test("every write asks for confirmation first, and a refusal stops the script", .spec("QRY-10"))
func writesAreConfirmed() async throws {
    let harness = try await Harness()
    _ = try await harness.run(
        """
        db.orders.insertMany([{ a: 1 }, { a: 2 }]);
        db.orders.updateMany({ a: { $gte: 1 } }, { $set: { b: true } });
        db.orders.replaceOne({ a: 1 }, { a: 1, replaced: true });
        db.orders.deleteOne({ a: 2 });
        db.orders.createIndex({ a: 1 });
        """)
    let kinds = harness.confirmed.withLock { $0 }.map { operation -> String in
        switch operation {
        case .insert: "insert"
        case .update(_, _, _, let multi, _): multi ? "updateMany" : "updateOne"
        case .replace: "replace"
        case .delete: "delete"
        case .createIndex: "createIndex"
        default: "other"
        }
    }
    #expect(kinds == ["insert", "updateMany", "replace", "delete", "createIndex"])

    let refusing = try await Harness()
    refusing.refuse.withLock { $0 = ScriptError(message: "This connection is read-only") }
    let error = await #expect(throws: ScriptError.self) {
        _ = try await refusing.run("db.orders.insertOne({ a: 1 });\nprint('after')")
    }
    #expect(error?.message == "This connection is read-only" && error?.line == 1)
    #expect(refusing.output.isEmpty)
}

@Test("errors carry their line; unsupported operations explain themselves", .spec("QRY-10"))
func errors() async throws {
    let harness = try await Harness()
    let reference = await #expect(throws: ScriptError.self) {
        _ = try await harness.run("const a = 1;\nmissing.call()")
    }
    #expect(reference?.line == 2 && reference?.message.hasPrefix("ReferenceError") == true)
    #expect(reference?.description.hasPrefix("Line 2: ") == true)
    #expect(reference.flatMap { $0.offset(in: "const a = 1;\nmissing.call()") } == 13 + (reference?.column ?? 1) - 1)

    let syntax = await #expect(throws: ScriptError.self) { _ = try await harness.run("db.users.find({ plan: 'pro' )") }
    #expect(syntax?.message.hasPrefix("SyntaxError") == true)

    for script in [
        "db.users.drop()", "db.runCommand({ ping: 1 })", "db.users.updateOne({}, [{ $set: { a: 1 } }])",
        "db.users.updateOne({}, { $set: { a: 1 } }, { upsert: true })",
    ] {
        let error = await #expect(throws: ScriptError.self) { _ = try await harness.run(script) }
        #expect(error?.line == 1, "\(script)")
    }
}

@Test("cursors page through large results in batches", .spec("QRY-10"))
func batching() async throws {
    let harness = try await Harness()
    let result = try await harness.run("db.orders.find({}).skip(5).toArray().length", batchSize: 7)
    #expect(result == .value(.int32(235)))
    let aggregate = try await harness.run(
        "db.orders.aggregate([{ $match: {} }]).toArray().length", batchSize: 50)
    #expect(aggregate == .value(.int32(240)))
}

@Test(
    "cancelling stops a script at its next database call or even inside a pure loop", .spec("QRY-10"),
    .timeLimit(.minutes(3)))
func cancellation() async throws {
    let harness = try await Harness()
    // A loop that never calls into Bison; bounded so its abandoned thread ends soon after the test.
    let task = Task {
        try await harness.run("print('looping');\nconst end = Date.now() + 1500;\nwhile (Date.now() < end) { }")
    }
    try await waitWhile { harness.output.isEmpty }
    task.cancel()
    await #expect(throws: CancellationError.self) { _ = try await task.value }
}

@Test("cursor limits and skips clamp instead of trapping", .spec("QRY-10"))
func extremeLimits() async throws {
    let harness = try await Harness()
    let result = try await harness.run(
        """
        const a = db.orders.find({}).limit(NumberLong("-9223372036854775808")).toArray().length;
        const b = db.orders.find({}).skip(NumberLong("9223372036854775807")).toArray().length;
        const c = db.orders.find({}).limit(-3).toArray().length;
        [a, b, c]
        """)
    guard case .value(.array(let values)) = result else {
        Issue.record("\(result)")
        return
    }
    #expect(values.map(\.value) == [.int32(240), .int32(0), .int32(3)])
}

@Test("dates without an offset are UTC, like mongosh", .spec("QRY-10"))
func isoDateIsUTC() async throws {
    let harness = try await Harness()
    let result = try await harness.run(
        """
        [ISODate("2026-09-28T12:34:56.789"), ISODate("2026-09-28T12:34:56.789Z"), ISODate("2026-09-28T12:34:56+02:00")]
        """)
    guard case .value(.array(let values)) = result else {
        Issue.record("\(result)")
        return
    }
    #expect(values.map(\.value) == [.date(1_790_598_896_789), .date(1_790_598_896_789), .date(1_790_591_696_000)])
}

@Test("regexes and __proto__ keys come back from the database exactly", .spec("QRY-10"))
func awkwardValuesRoundTrip() async throws {
    let harness = try await Harness()
    let namespace = MongoNamespace(database: "qa_shop", collection: "awkward")
    let stored: BSONDocument = [
        "re": .regex(BSONRegex(pattern: "a/b\\d+'\"", options: "im")),
        "nested": ["__proto__": ["polluted": true], "constructor": 1],
    ]
    _ = try await harness.client.insert([stored], into: namespace)
    let result = try await harness.run(
        """
        const d = db.awkward.findOne({});
        print(({}).polluted === undefined, d.re.source, d.re.flags);
        db.awkward.insertOne({ copy: true, re: d.re, nested: d.nested });
        db.awkward.findOne({ copy: true })
        """)
    #expect(harness.output.first == "true a\\/b\\d+'\" im")
    guard case .value(.document(let copy)) = result else {
        Issue.record("\(result)")
        return
    }
    #expect(copy["re"] == stored["re"])
    #expect(copy["nested"] == stored["nested"])
}

@Test("explain never runs a write pipeline a second time, unconfirmed", .spec("QRY-10"))
func explainRefusesWrites() async throws {
    let harness = try await Harness()
    let error = await #expect(throws: ScriptError.self) {
        _ = try await harness.run("db.orders.aggregate([{ $out: 'copy' }]).explain()")
    }
    #expect(error?.message.contains("$out") == true || error?.message.contains("writes") == true)
    // The one confirmed run is aggregate()'s own (mongosh runs $out at once); explain didn't run it again.
    #expect(harness.confirmed.withLock { $0.count } == 1)
}

@Test("metadata helpers: counts, indexes, collection names, stats, explain", .spec("QRY-10"))
func metadataHelpers() async throws {
    let harness = try await Harness()
    _ = try await harness.run(
        """
        print(db.orders.estimatedDocumentCount());
        print(db.orders.getIndexes().map(i => i.name).join(","));
        print(db.getCollectionNames().includes("users"), db.getSiblingDB("qa_types").getCollectionNames().join(","));
        print(db.users.stats().count > 0, db.stats().collections);
        print(typeof db.orders.find({ status: "paid" }).explain(), typeof db.orders.aggregate([{ $match: {} }]).explain());
        sleep(20);
        print(db.users.find({}).pretty().limit(1).toArray().length);
        """)
    #expect(harness.output == ["240", "_id_", "true all_types", "true 3", "object object", "1"])
}

@Test("wrong arguments to writes and index calls explain themselves", .spec("QRY-10"))
func writeArgumentErrors() async throws {
    let harness = try await Harness()
    let cases: [(String, String)] = [
        ("db.orders.insertMany('nope')", "array of documents"),
        ("db.orders.insertOne(5)", "expect documents"),
        ("db.orders.insertMany([])", "at least one document"),
        ("db.orders.updateOne({}, 5)", "update document"),
        ("db.orders.replaceOne({}, 5)", "replacement document"),
        ("db.orders.createIndex({})", "index keys"),
        ("db.orders.find({}).hint({ a: 1 }).toArray()", "hint() isn't supported"),
    ]
    for (script, expected) in cases {
        let error = await #expect(throws: ScriptError.self) { _ = try await harness.run(script) }
        #expect(error?.message.contains(expected) == true, "\(script): \(error?.message ?? "")")
    }
}

@Test("a write pipeline runs once after confirmation; index create and drop confirm", .spec("QRY-10"))
func writePipelineAndIndexes() async throws {
    let harness = try await Harness()
    let result = try await harness.run(
        """
        db.orders.aggregate([{ $match: { status: "paid" } }, { $out: "paid_copy" }]);
        const name = db.orders.createIndex({ status: 1 });
        db.orders.dropIndex(name);
        print(name);
        """)
    #expect(harness.output == ["status_1"])
    let kinds = harness.confirmed.withLock { $0 }.map { operation -> String in
        switch operation {
        case .aggregate(_, _, let allowed): allowed ? "aggregateWrite" : "aggregate"
        case .createIndex: "createIndex"
        case .dropIndex: "dropIndex"
        default: "other"
        }
    }
    #expect(kinds == ["aggregateWrite", "createIndex", "dropIndex"])
    #expect(harness.info.contains("The pipeline ran."))
    #expect(
        result == .value(.string("status_1")) || result == .none
            || { if case .value = result { true } else { false } }())
}

@Test("printing shows plain values as JavaScript does and documents in shell syntax", .spec("QRY-10"))
func printing() async throws {
    let harness = try await Harness()
    _ = try await harness.run(
        """
        print(3000000000, 1.5, null, undefined, true);
        print({ a: NumberLong("5"), when: new Date(0) });
        print(db.orders);
        print([1, 2]);
        """)
    #expect(harness.output[0] == "3000000000 1.5 null undefined true")
    #expect(
        harness.output[1].contains(#"a: NumberLong("5")"#)
            && harness.output[1].contains("ISODate(\"1970-01-01T00:00:00.000Z\")"))
    #expect(harness.output[2] == "qa_shop.orders")
    #expect(harness.output[3].contains("1") && harness.output[3].contains("2"))
}

@Test("script errors map to editor offsets", .spec("QRY-10"))
func errorOffsets() {
    let error = ScriptError(message: "x", line: 3, column: 2)
    #expect(error.offset(in: "a\nbc\ndef") == 6)
    #expect(ScriptError(message: "x").offset(in: "a") == nil)
    #expect(ScriptError(message: "x", line: 9).offset(in: "a") == nil)
    #expect(ScriptError(message: "x").description == "x")
}
