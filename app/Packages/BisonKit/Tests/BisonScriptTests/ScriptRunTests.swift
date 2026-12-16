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

// MARK: Cursor lifetime (M30)

@Test("findOne closes its cursor before the next one opens", .spec("QRY-10"))
func findOneClosesItsCursor() async throws {
    let (harness, client) = try await recordingHarness()
    _ = try await harness.run("for (let i = 0; i < 5; i++) db.users.findOne({ plan: 'pro' });\nundefined")
    let calls = client.calls.withLock { $0 }
    #expect(calls.openAtOpen == [0, 0, 0, 0, 0])
    #expect(calls.closed == 5)
    // findOne doesn't add a "read 1 document" line per call.
    #expect(!harness.calls.contains("read 1 document"))
    #expect(ScriptSession.readSummary(1) == "read 1 document" && ScriptSession.readSummary(2) == "read 2 documents")
}

@Test("a cursor whose last batch arrived is closed at once, even if the script never asks again", .spec("QRY-10"))
func exhaustedCursorsCloseEarly() async throws {
    let (harness, client) = try await recordingHarness()
    let result = try await harness.run(
        """
        const c = db.users.find({}).limit(2);
        const first = c.next();
        const all = db.orders.find({ status: "paid" }).toArray();
        [c.hasNext(), c.next() !== null, c.hasNext(), all.length]
        """)
    #expect(result == .value(.array(BSONDocument(array: [true, true, false, .int32(48)]))))
    let calls = client.calls.withLock { $0 }
    #expect(calls.openAtOpen == [0, 0])
    #expect(calls.closed == 2)
    #expect(harness.calls.contains("read 2 documents") && harness.calls.contains("read 48 documents"))
}

@Test("a cursor closed by the script is gone; reading a closed cursor id is refused", .spec("QRY-10"))
func closedCursors() async throws {
    let (harness, client) = try await recordingHarness()
    // Batches of 7: the cursor still has documents to read when the script closes it.
    _ = try await harness.run(
        """
        const c = db.orders.find({});
        c.next();
        c.close();
        print(c.hasNext());
        """, batchSize: 7)
    #expect(harness.output == ["false"])
    #expect(client.calls.withLock { $0.closed == 1 && $0.open.isEmpty })
    let session = ScriptSession(
        environment: ScriptEnvironment(client: client, database: "qa_shop") { _, _ in
        } log: { _, _ in
        })
    #expect(throws: ScriptError.self) { _ = try session.handle("nextBatch", "{ id: 42 }") }
}

// MARK: Async code (L30)

@Test(
    "an error in async code fails the run with its message and line", .spec("QRY-10"),
    arguments: [
        (
            "async function main() {\n  await null;\n  throw new Error(\"async failure\");\n}\nmain()", "async failure",
            3
        ),
        ("Promise.resolve(1).then(() => {\n  missing.call();\n});\nprint('sync');", "ReferenceError", 2),
        ("const p = Promise.resolve(1).then(x => x * 2);\np.then(() => { throw new Error('later') });\n1", "later", 2),
        ("Promise.resolve().then(() => Promise.reject(new Error('inner')));\n2", "inner", 1),
        ("Promise.reject(new Error('r')).finally(() => {});\n3", "r", 1),
        // Promises a script makes itself, not only those then/catch/finally make.
        ("Promise.reject(new Error('rejected'));\n4", "rejected", 1),
        ("new Promise((resolve, reject) => reject(new Error('constructed')));\n5", "constructed", 1),
        ("Promise.all([1, Promise.reject(new Error('all'))]);\n6", "all", 1),
        (
            "const p = Promise.resolve(1);\nPromise.race([new Promise(() => {}), Promise.reject(new Error('race'))]);\n7",
            "race", 2
        ),
    ])
func asyncErrorsFailTheRun(script: String, message: String, line: Int) async throws {
    let harness = try await Harness()
    let error = await #expect(throws: ScriptError.self) { _ = try await harness.run(script) }
    #expect(error?.message.contains(message) == true, "\(error?.message ?? "")")
    #expect(error?.line == line)
}

@Test("rejections a script handles don't fail the run, however the promise was made", .spec("QRY-10"))
func handledRejectionsFromAnyPromise() async throws {
    let harness = try await Harness()
    let result = try await harness.run(
        """
        Promise.reject(new Error("one")).catch(() => {});
        new Promise((_, reject) => reject(new Error("two"))).then(null, () => {});
        Promise.allSettled([Promise.reject(new Error("three"))]);
        Promise.all([Promise.reject(new Error("four"))]).catch(() => {});
        (async () => { try { await Promise.reject(new Error("five")); } catch (e) {} })();
        const later = Promise.reject(new Error("six"));
        Promise.resolve().then(() => later.catch(() => {}));
        new Promise((resolve) => resolve(Promise.reject(new Error("seven")))).catch(() => {});
        class Deferred extends Promise {}
        print(Promise.resolve(1) instanceof Promise, (async () => 1)() instanceof Promise,
          Promise.resolve(1) instanceof Deferred, new Deferred((r) => r(1)) instanceof Deferred, Promise.name);
        8
        """)
    #expect(harness.output == ["true true false true Promise"])
    #expect(result == .value(.int32(8)))
    let notAFunction = await #expect(throws: ScriptError.self) { _ = try await harness.run("new Promise(5)") }
    #expect(notAFunction?.message.hasPrefix("TypeError") == true, "\(notAFunction?.message ?? "")")
}

@Test("an async function's own promise is checked when it's the script's final value", .spec("QRY-10"))
func asyncFunctionPromiseAsFinalValue() async throws {
    let harness = try await Harness()
    let error = await #expect(throws: ScriptError.self) {
        _ = try await harness.run("async function main() {\n  throw new Error('final');\n}\nmain()")
    }
    #expect(error?.message.contains("final") == true && error?.line == 2)
    // JavaScriptCore doesn't let a script see an async function's own promise otherwise (no rejection hook), so one
    // that isn't the final value and that nothing handles goes unnoticed: SPEC QRY-10 says so.
    let result = try await harness.run("async function main() { throw new Error('lost'); }\nmain();\n9")
    #expect(result == .value(.int32(9)))
}

@Test("handled rejections don't fail the run, and an async script's value is what it resolves to", .spec("QRY-10"))
func handledAsyncCode() async throws {
    let harness = try await Harness()
    let result = try await harness.run(
        """
        Promise.reject(new Error("one")).catch(e => print("caught", e.message));
        (async () => {
          try { await Promise.resolve().then(() => { throw new Error("two"); }); } catch (e) { print("caught", e.message); }
        })();
        const later = Promise.resolve().then(() => { throw new Error("three"); });
        Promise.resolve().then(() => later.catch(e => print("caught", e.message)));
        print(Promise.resolve(1) instanceof Promise, Promise.resolve(1).then(x => x) instanceof Promise);
        (async () => db.users.countDocuments({ plan: "pro" }))()
        """)
    #expect(harness.output.first == "true true")
    #expect(Set(harness.output.dropFirst()) == ["caught one", "caught two", "caught three"])
    #expect(result == .value(.int32(30)))
}

@Test("a refused write inside async code still stops the run", .spec("QRY-10"))
func refusalInAsyncCode() async throws {
    let harness = try await Harness()
    harness.refuse.withLock { $0 = ScriptError(message: "Refused") }
    let error = await #expect(throws: ScriptError.self) {
        _ = try await harness.run(
            "(async () => {\n  try { db.orders.insertOne({ a: 1 }); } catch (e) {}\n})();\nprint('after');")
    }
    #expect(error?.message == "Refused" && error?.line == 2)
    #expect(harness.output.isEmpty)
}
