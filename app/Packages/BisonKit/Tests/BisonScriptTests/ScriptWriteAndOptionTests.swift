import BSONCore
import BisonDomain
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Synchronization
import Testing

@testable import BisonScript

private func recordingHarness() async throws -> (Harness, RecordingClient) {
    let base = try await InMemoryDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let client = RecordingClient(base)
    return (Harness(client: client), client)
}

private let users = MongoNamespace(database: "qa_shop", collection: "users")

// MARK: Update and replacement documents (C4)

@Test(
    "an update without operators is refused before anything is counted, confirmed or sent",
    .spec("QRY-10"),
    arguments: [
        #"db.users.updateOne({ email: "user1@example.com" }, { plan: "pro" })"#,
        #"db.users.updateMany({ plan: "free" }, { plan: "pro", $set: { a: 1 } })"#,
        #"db.users.updateOne({ email: "user1@example.com" }, {})"#,
    ])
func updateWithoutOperatorsIsRefused(script: String) async throws {
    let (harness, client) = try await recordingHarness()
    let error = await #expect(throws: ScriptError.self) { _ = try await harness.run(script) }
    let message = try #require(error?.message)
    #expect(
        message.contains(WriteDocumentRules.updateWithoutOperators.title)
            || message.contains(WriteDocumentRules.emptyUpdate.title), "\(message)")
    #expect(error?.line == 1)
    #expect(harness.asked.withLock { $0 } == 0)
    #expect(client.calls.withLock { $0.writes.isEmpty && $0.counts.isEmpty })
    let user = try await client.find(FindQuery(filter: ["email": "user1@example.com"]), in: users).documents.first
    #expect(user?["name"] == "User 1")
}

@Test("a replacement with update operators is refused before anything is confirmed or sent", .spec("QRY-10"))
func replacementWithOperatorsIsRefused() async throws {
    let (harness, client) = try await recordingHarness()
    let error = await #expect(throws: ScriptError.self) {
        _ = try await harness.run(#"db.users.replaceOne({ email: "user1@example.com" }, { $set: { plan: "pro" } })"#)
    }
    #expect(error?.message.contains(WriteDocumentRules.replacementWithOperators.title) == true)
    #expect(harness.asked.withLock { $0 } == 0)
    #expect(client.calls.withLock { $0.writes.isEmpty })
}

@Test("operator updates and plain replacements still run", .spec("QRY-10"))
func validUpdatesStillRun() async throws {
    let (harness, client) = try await recordingHarness()
    _ = try await harness.run(
        """
        db.users.updateOne({ email: "user1@example.com" }, { $set: { plan: "pro" } });
        db.users.replaceOne({ email: "user2@example.com" }, { email: "user2@example.com", replaced: true });
        """)
    #expect(client.calls.withLock { $0.writes } == ["update", "replace"])
    #expect(harness.confirmed.withLock { $0.count } == 2)
}

// MARK: Declined writes (H2)

@Test("a declined write stops the run even when the script catches it", .spec("QRY-10"))
func declinedWriteIsSticky() async throws {
    let (harness, client) = try await recordingHarness()
    harness.refuse.withLock { $0 = ScriptError(message: "The write was cancelled, so the script stopped.") }
    let error = await #expect(throws: ScriptError.self) {
        _ = try await harness.run(
            """
            let caught = 0;
            for (const n of [1, 2, 3]) { try { db.orders.insertOne({ n }); } catch (e) { caught += 1; } }
            print("after", caught);
            """)
    }
    #expect(error?.message == "The write was cancelled, so the script stopped.")
    #expect(error?.line == 2)
    // Asked once: the catch didn't let the loop ask again, and nothing was written or printed.
    #expect(harness.asked.withLock { $0 } == 1)
    #expect(client.calls.withLock { $0.writes.isEmpty })
    #expect(harness.output.isEmpty)
}

@Test("a refusal caught in a script that then finishes still fails the run", .spec("QRY-10"))
func caughtRefusalStillFails() async throws {
    let (harness, _) = try await recordingHarness()
    harness.refuse.withLock { $0 = ScriptError(message: "This connection is read-only") }
    let error = await #expect(throws: ScriptError.self) {
        _ = try await harness.run("try { db.orders.deleteMany({}) } catch (e) {}\nconst after = 1;\nafter")
    }
    #expect(error?.message == "This connection is read-only" && error?.line == 1)
}

// MARK: Options (M27)

@Test("find and findOne take their third argument as cursor options", .spec("QRY-10"))
func findOptionsAreHonoured() async throws {
    let (harness, _) = try await recordingHarness()
    let result = try await harness.run(
        """
        const viaOptions = db.users.find({}, { email: 1, _id: 0 }, { sort: { email: -1 }, skip: 1, limit: 2 }).toArray();
        const viaMethods = db.users.find({}, { email: 1, _id: 0 }).sort({ email: -1 }).skip(1).limit(2).toArray();
        const one = db.users.findOne({ name: "user 5" }, null, { collation: { locale: "en", strength: 2 } });
        [JSON.stringify(viaOptions) === JSON.stringify(viaMethods), viaOptions.length, one && one.name]
        """)
    #expect(result == .value(.array(BSONDocument(array: [true, .int32(2), "User 5"]))))
}

@Test(
    "options a read or insert can't honour are refused instead of dropped", .spec("QRY-10"),
    arguments: [
        (#"db.users.find({}, {}, { hint: { email: 1 } }).toArray()"#, "The hint option"),
        (#"db.users.findOne({}, {}, { readConcern: { level: "majority" } })"#, "The readConcern option"),
        (#"db.users.countDocuments({}, { limit: 5 })"#, "The limit option"),
        (#"db.users.count({}, { collation: "en" })"#, "The collation option has a value of the wrong type"),
        (#"db.users.distinct("plan", {}, { hint: { plan: 1 } })"#, "The hint option"),
        (#"db.users.estimatedDocumentCount({ maxTimeMS: 5 })"#, "The maxTimeMS option"),
        (#"db.users.insertOne({ a: 1 }, { writeConcern: { w: 0 } })"#, "The writeConcern option"),
        (#"db.users.insertMany([{ a: 1 }], { bypassDocumentValidation: true })"#, "bypassDocumentValidation"),
        (#"db.users.insertMany([{ a: 1 }], { ordered: false })"#, "Unordered inserts"),
        // A cursor the script returns without opening still mustn't lose its options on the way to Results.
        (#"const unused = 1;\#ndb.users.find({}, {}, { hint: { email: 1 } })"#, "The hint option"),
    ])
func unsupportedOptionsAreRefused(script: String, expected: String) async throws {
    let (harness, client) = try await recordingHarness()
    let error = await #expect(throws: ScriptError.self) { _ = try await harness.run(script) }
    #expect(error?.message.contains(expected) == true, "\(script): \(error?.message ?? "")")
    #expect(harness.asked.withLock { $0 } == 0)
    #expect(client.calls.withLock { $0.writes.isEmpty })
}

@Test(
    "an aggregation refuses find's options instead of dropping them", .spec("QRY-10"),
    arguments: [
        // A dropped sort would make the limit pick the wrong five.
        (#"db.users.aggregate([{ $match: {} }]).sort({ email: -1 }).limit(5).toArray()"#, "$sort"),
        (#"db.users.aggregate([], { sort: { email: -1 } }).toArray()"#, "$sort"),
        (#"db.users.aggregate([], { filter: { plan: "pro" } }).toArray()"#, "$match"),
        (#"db.users.aggregate([]).projection({ email: 1 }).toArray()"#, "$project"),
        // A trailing cursor is checked too, before it goes to Results, and so is explain.
        (#"const x = 1;\#ndb.users.aggregate([], { projection: { email: 1 } })"#, "$project"),
        (#"db.users.aggregate([{ $match: {} }]).sort({ email: 1 }).explain()"#, "$sort"),
    ])
func aggregationRefusesFindOptions(script: String, stage: String) async throws {
    let (harness, client) = try await recordingHarness()
    let error = await #expect(throws: ScriptError.self) { _ = try await harness.run(script) }
    #expect(error?.message.contains("add a \(stage) stage") == true, "\(script): \(error?.message ?? "")")
    #expect(client.calls.withLock { $0.opened.isEmpty && $0.explains.isEmpty })
}

@Test(
    "find refuses the options only an aggregation takes", .spec("QRY-10"),
    arguments: [
        #"db.users.find({}, {}, { allowDiskUse: true }).toArray()"#,
        #"db.users.find({}).allowDiskUse().toArray()"#,
        #"db.users.find({}, {}, { pipeline: [{ $match: {} }] }).toArray()"#,
        #"db.users.find({}).allowDiskUse().explain()"#,
    ])
func findRefusesAggregateOptions(script: String) async throws {
    let (harness, client) = try await recordingHarness()
    let error = await #expect(throws: ScriptError.self) { _ = try await harness.run(script) }
    #expect(error?.message.contains("use aggregate()") == true, "\(script): \(error?.message ?? "")")
    #expect(client.calls.withLock { $0.opened.isEmpty && $0.explains.isEmpty })
}

@Test(
    "aggregate takes its stages as separate arguments, as mongosh does, without reading one as options", .spec("QRY-10")
)
func aggregateTakesStagesAsArguments() async throws {
    let (harness, client) = try await recordingHarness()
    let result = try await harness.run(
        #"db.users.aggregate({ $match: { plan: "pro" } }, { $limit: 2 }).toArray().length"#)
    #expect(result == .value(.int32(2)))
    guard case .aggregate(let pipeline, let allowDiskUse, let collation)? = client.calls.withLock({ $0.opened.first })
    else {
        Issue.record("not read through the run's cursor session")
        return
    }
    #expect(pipeline == [["$match": ["plan": "pro"]], ["$limit": 2]] && !allowDiskUse && collation == nil)
}

@Test("allowDiskUse and a time limit reach an aggregation's cursor", .spec("QRY-10"))
func aggregationOptionsReachTheCursor() async throws {
    let (harness, client) = try await recordingHarness()
    _ = try await harness.run(
        """
        db.users.aggregate([{ $match: { plan: "pro" } }], { allowDiskUse: true, maxTimeMS: 4321 }).toArray();
        db.users.aggregate([{ $match: { plan: "pro" } }]).allowDiskUse().maxTimeMS(1234).toArray();
        """)
    let opened = client.calls.withLock { $0.opened }
    #expect(opened.map { if case .aggregate(_, let disk, _) = $0 { disk } else { false } } == [true, true])
    let limits = client.calls.withLock { $0.timeLimits.filter { $0.call == "openCursor" }.map(\.maxTimeMS) }
    #expect(limits == [4321, 1234])
}

@Test("a trailing cursor's own time limit and allowDiskUse apply to the results it shows", .spec("QRY-10"))
func trailingCursorOptionsApply() async throws {
    let (harness, client) = try await recordingHarness()
    let viaFind = try await harness.run(#"db.users.find({ plan: "pro" }).maxTimeMS(1234)"#)
    let viaAggregate = try await harness.run(
        #"db.users.aggregate([{ $match: { plan: "pro" } }], { allowDiskUse: true })"#)
    // Read through the run's session (Results couldn't carry them), with them.
    for result in [viaFind, viaAggregate] {
        guard case .value(.array(let rows)) = result else {
            Issue.record("\(result)")
            continue
        }
        #expect(rows.count == 30)
    }
    let opened = client.calls.withLock { $0.opened }
    guard opened.count == 2, case .find = opened[0], case .aggregate(_, true, _) = opened[1] else {
        Issue.record("not read through the run's cursor session: \(opened)")
        return
    }
    let limits = client.calls.withLock { $0.timeLimits.filter { $0.call == "openCursor" }.map(\.maxTimeMS) }
    #expect(limits == [1234, FindQuery.defaultMaxTimeMS])
}

@Test("a trailing aggregation's skip and limit go to Results with it", .spec("QRY-10"))
func trailingAggregationKeepsPaging() async throws {
    let (harness, _) = try await recordingHarness()
    let result = try await harness.run(#"db.users.aggregate([{ $match: { plan: "pro" } }]).skip(2).limit(5)"#)
    guard case .query(.aggregate(_, let pipeline), _) = result else {
        Issue.record("\(result)")
        return
    }
    #expect(pipeline == [["$match": ["plan": "pro"]], ["$skip": .int64(2)], ["$limit": .int64(5)]])
}

@Test("explain runs the pipeline the cursor would read, and refuses what it can't explain as asked", .spec("QRY-10"))
func explainMatchesTheCursor() async throws {
    let (harness, client) = try await recordingHarness()
    _ = try await harness.run(#"db.users.aggregate([{ $match: { plan: "pro" } }]).skip(1).limit(2).explain()"#)
    #expect(
        client.calls.withLock { $0.explains }
            == [.aggregate([["$match": ["plan": "pro"]], ["$skip": .int64(1)], ["$limit": .int64(2)]])])
    for (script, expected) in [
        (#"db.users.aggregate([], { collation: { locale: "en" } }).explain()"#, "collation"),
        (#"db.users.find({}, {}, { hint: { email: 1 } }).explain()"#, "The hint option"),
    ] {
        let error = await #expect(throws: ScriptError.self) { _ = try await harness.run(script) }
        #expect(error?.message.contains(expected) == true, "\(script): \(error?.message ?? "")")
    }
    #expect(client.calls.withLock { $0.explains.count } == 1)
}

@Test("a trailing read fetches no more than Results lists", .spec("QRY-10"))
func trailingReadFetchesOnlyWhatItShows() async throws {
    let many = MongoNamespace(database: "qa_shop", collection: "many")
    let base = try await InMemoryDatabaseConnector(documents: [
        many: (0..<1_500).map { ["_id": .int32(Int32($0))] }
    ]).connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let client = RecordingClient(base)
    let harness = Harness(client: client)
    let result = try await harness.run(#"db.many.aggregate([{ $match: {} }], { collation: { locale: "en" } })"#)
    guard case .value(.array(let rows)) = result else {
        Issue.record("\(result)")
        return
    }
    // One more than Results lists, so it can say there are more; the second batch asks for just that one.
    #expect(rows.count == 1_001)
    #expect(client.calls.withLock { $0.batches.map(\.max) } == [1_000, 1])
}

@Test("a query refused for its options isn't what Results falls back to", .spec("QRY-10"))
func refusedQueryIsNoFallback() async throws {
    let (harness, _) = try await recordingHarness()
    let result = try await harness.run(
        "try { db.users.find({}, {}, { hint: { email: 1 } }).toArray(); } catch (e) { print(e.message); }")
    #expect(result == ScriptResult.none)
    #expect(harness.output.first?.hasPrefix("The hint option") == true)
}

@Test("default insert options pass", .spec("QRY-10"))
func defaultInsertOptionsPass() async throws {
    let (harness, client) = try await recordingHarness()
    _ = try await harness.run(
        """
        db.orders.insertMany([{ a: 1 }, { a: 2 }], { ordered: true, bypassDocumentValidation: false });
        db.orders.insertOne({ a: 3 }, {});
        """)
    #expect(client.calls.withLock { $0.writes } == ["insert", "insert"])
}

@Test("collation and maxTimeMS reach countDocuments, cursor.count and distinct", .spec("QRY-10"))
func readCollationsReachTheServer() async throws {
    let (harness, client) = try await recordingHarness()
    let collation: BSONDocument = ["locale": "en", "strength": 2]
    let result = try await harness.run(
        """
        const c = { locale: "en", strength: 2 };
        const counted = db.users.countDocuments({ name: "user 5" }, { collation: c, maxTimeMS: 1234 });
        const viaCursor = db.users.find({ name: "user 5" }).collation(c).maxTimeMS(99).count();
        db.users.distinct("plan", { country: "DE" }, { collation: c, maxTimeMS: 77 });
        [counted, viaCursor]
        """)
    #expect(result == .value(.array(BSONDocument(array: [.int32(1), .int32(1)]))))
    let counts = client.calls.withLock { $0.counts }
    #expect(counts.map(\.collation) == [collation, collation])
    #expect(counts.map(\.maxTimeMS) == [1234, 99])
    guard case .aggregate(_, _, let distinctCollation)? = client.calls.withLock({ $0.opened.last }) else {
        Issue.record("distinct didn't read through the run's cursor session")
        return
    }
    #expect(distinctCollation == collation)
}

@Test("a $out pipeline's collation and allowDiskUse go with it", .spec("QRY-10"))
func writePipelineOptionsAreHonoured() async throws {
    let (harness, client) = try await recordingHarness()
    _ = try await harness.run(
        """
        db.orders.aggregate([{ $match: { status: "PAID" } }, { $out: "paid_copy" }],
          { collation: { locale: "en", strength: 2 }, allowDiskUse: true });
        """)
    #expect(harness.confirmed.withLock { $0.count } == 1)
    let opened = client.calls.withLock { $0.opened }
    guard case .aggregate(let pipeline, let allowDiskUse, let collation)? = opened.first, opened.count == 1 else {
        Issue.record("the pipeline didn't run through the run's cursor session: \(opened)")
        return
    }
    #expect(pipeline.count == 2 && allowDiskUse && collation == ["locale": "en", "strength": 2])
    // It ran once, and its server cursor is closed.
    #expect(client.calls.withLock { $0.open.isEmpty && $0.aggregates.isEmpty })
}

/// Whether any cursor the run opened runs a pipeline that writes.
private func openedAWrite(_ client: RecordingClient) -> Bool {
    client.calls.withLock { calls in
        calls.opened.contains { request in
            guard case .aggregate(let pipeline, _, _) = request else { return false }
            return !SafetyValidator.writeStages(in: pipeline, database: "qa_shop").isEmpty
        }
    } || client.calls.withLock { !$0.aggregates.isEmpty }
}

@Test(
    "a write pipeline hidden from the prelude never runs from the script's final value", .spec("QRY-10"),
    arguments: [
        // `in` doesn't see the stage, so the prelude takes it for a read; with a collation the engine reads it itself.
        #"db.orders.aggregate([new Proxy({ $out: "copy" }, { has: () => false })], { collation: { locale: "en" } })"#,
        // Without one it would go to Results as a query.
        #"db.orders.aggregate([new Proxy({ $merge: { into: "copy" } }, { has: () => false })])"#,
    ])
func hiddenWritePipelineIsRefused(script: String) async throws {
    let (harness, client) = try await recordingHarness()
    let error = await #expect(throws: ScriptError.self) { _ = try await harness.run(script) }
    #expect(error?.message.contains("$out or $merge") == true, "\(error?.message ?? "")")
    #expect(harness.asked.withLock { $0 } == 0)
    #expect(!openedAWrite(client))
}

@Test(
    "a script can't replace the functions the engine reads its result through", .spec("QRY-10"),
    arguments: [
        #"__bisonResult = () => '{ cursor: { namespace: { database: "qa_shop", collection: "orders" }, kind: "aggregate", spec: { pipeline: [{ $out: "copy" }], collation: { locale: "en" } } } }';"#,
        #"Object.defineProperty(globalThis, "__bisonResult", { value: () => '{ cursor: { namespace: { database: "qa_shop", collection: "orders" }, kind: "aggregate", spec: { pipeline: [{ $out: "copy" }] } } }' });"#,
        #"__bisonSettle = () => {}; __bisonRejection = () => null; delete globalThis.__bisonResult;"#,
    ])
func engineFunctionsCantBeReplaced(script: String) async throws {
    let (harness, client) = try await recordingHarness()
    // Either the change is ignored (plain assignment) or refused (a TypeError); the crafted pipeline never runs.
    if let result = try? await harness.run(script + "\nundefined") { #expect(result == ScriptResult.none) }
    #expect(harness.asked.withLock { $0 } == 0)
    #expect(!openedAWrite(client))
    let globals = try await harness.run(
        """
        ["__bisonResult", "__bisonSettle", "__bisonRejection"].map((name) => {
          const d = Object.getOwnPropertyDescriptor(globalThis, name);
          return typeof d.value === "function" && !d.writable && !d.configurable && !d.enumerable;
        })
        """)
    #expect(globals == .value(.array(BSONDocument(array: [true, true, true]))))
}

@Test("a trailing aggregation with a collation shows results read with it", .spec("QRY-10"))
func trailingAggregationKeepsCollation() async throws {
    let (harness, client) = try await recordingHarness()
    let result = try await harness.run(
        #"db.users.aggregate([{ $match: { plan: "pro" } }], { collation: { locale: "en", strength: 2 } })"#)
    guard case .value(.array(let rows)) = result else {
        Issue.record("\(result)")
        return
    }
    #expect(rows.count == 30)
    guard case .aggregate(_, _, let collation)? = client.calls.withLock({ $0.opened.last }) else {
        Issue.record("not read through the run's cursor session")
        return
    }
    #expect(collation == ["locale": "en", "strength": 2])
    // Without a collation it stays a query that Results runs and pages.
    let plain = try await harness.run(#"db.users.aggregate([{ $match: { plan: "pro" } }])"#)
    guard case .query(.aggregate(let collection, let pipeline), _) = plain else {
        Issue.record("\(plain)")
        return
    }
    #expect(collection == "users" && pipeline == [["$match": ["plan": "pro"]]])
}
