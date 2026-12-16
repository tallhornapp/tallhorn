import BSONCore
import BisonDomain
import BisonFeatures
import BisonScript
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

private func scriptBuilder(
    environment: ConnectionEnvironment = .none, readOnly: Bool = false, leftLooping: Int = 0
) async -> (QueryBuilderModel, WorkspaceModel) {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h", environment: environment, isReadOnly: readOnly)
    let workspace = WorkspaceModel(connections: [profile], connector: InMemoryDatabaseConnector())
    // Its own count of scripts left looping: the real one is shared by every test running at the same time.
    let builder = QueryBuilderModel(workspace: workspace, store: InMemorySavedQueries(), abandonedRuns: { leftLooping })
    builder.target = QueryBuilderModel.Target(connectionID: profile.id, database: "qa_shop")
    await builder.loadTargetLists()
    return (builder, workspace)
}

@Test("a script prints to the console and its last query fills the Results tab", .spec("QRY-10"))
func scriptConsoleAndResults() async {
    let (builder, _) = await scriptBuilder()
    builder.text = """
        const n = db.users.countDocuments({ plan: "pro" });
        print("pro users:", n);
        db.orders.find({ status: "paid" }).limit(5);
        """
    await builder.runAndWait()
    #expect(builder.error == nil)
    #expect(builder.console.contains { $0.kind == .output && $0.text == "pro users: 30" })
    #expect(builder.console.contains { $0.kind == .call && $0.text.contains("countDocuments") })
    #expect(builder.console.last?.text.hasPrefix("Finished in") == true)
    guard case .loaded(.documents(let documents, _)) = builder.result else {
        Issue.record("\(builder.result)")
        return
    }
    #expect(documents.count == 5 && documents.allSatisfy { $0["status"] == "paid" })
    #expect(builder.outputTab == .results)
    #expect(builder.resultNamespace == MongoNamespace(database: "qa_shop", collection: "orders"))

    builder.clearConsole()
    #expect(builder.console.isEmpty)
}

@Test("a script runs while up to two cancelled ones still loop, and the console says so", .spec("QRY-10"))
func scriptBesideLoopingOnes() async {
    for left in 0...2 {
        let (builder, _) = await scriptBuilder(leftLooping: left)
        builder.text = "print('ran');\nprint('through')"
        await builder.runAndWait()
        #expect(builder.error == nil)
        #expect(builder.console.filter { $0.kind == .output }.map(\.text) == ["ran", "through"])
        let warnings = builder.console.filter { $0.kind == .warning }.map(\.text)
        #expect(
            warnings
                == (left == 0
                    ? []
                    : [
                        "A cancelled script is still running a JavaScript loop in the background; it stops when the loop ends."
                    ]))
    }
}

@Test("a fourth script doesn't start while three cancelled ones still loop, and says what to do", .spec("QRY-10"))
func scriptRefusedBesideThreeLoopingOnes() async {
    let (builder, _) = await scriptBuilder(leftLooping: 3)
    builder.text = "print('ran');\ndb.orders.insertOne({ a: 1 })"
    await builder.runAndWait()
    #expect(
        builder.error?.message
            == "3 cancelled scripts are still running JavaScript loops. Quit and reopen Tallhorn to stop them before running another script."
    )
    #expect(builder.console.isEmpty && builder.result == .idle)
    #expect(builder.scriptGate == nil && !builder.isRunning)
}

@Test("a script's value shows as results: documents, a count, or plain values", .spec("QRY-10"))
func scriptValues() async {
    let (builder, _) = await scriptBuilder()
    builder.text = "const a = 1;\ndb.orders.distinct('status')"
    await builder.runAndWait()
    #expect(
        builder.result.value.map { if case .values(let values, _) = $0 { values.count == 5 } else { false } } == true)
    builder.text = "const a = 1;\ndb.orders.countDocuments({})"
    await builder.runAndWait()
    #expect(builder.result.value == .count(240) && builder.outputTab == .results)
    builder.text = "print('only prints');\nundefined"
    await builder.runAndWait()
    // Nothing to show but the console; the last query is the only fallback, and there was none.
    #expect(builder.result == .idle && builder.outputTab == .console)
}

@Test("a failing script shows its error in the console and underlines its line", .spec("QRY-10"))
func scriptErrors() async {
    let (builder, _) = await scriptBuilder()
    builder.text = "print('before');\nnotDefined()"
    await builder.runAndWait()
    #expect(builder.error?.message.hasPrefix("Line 2: ReferenceError") == true)
    #expect((builder.error?.offset ?? 0) >= 17)
    #expect(builder.console.map(\.kind) == [.output, .error])
    #expect(builder.outputTab == .console && builder.result == .idle)
}

@Test("a script's write waits for confirmation; declining stops the script", .spec("QRY-10"), .timeLimit(.minutes(3)))
func scriptWriteConfirmation() async throws {
    let (builder, workspace) = await scriptBuilder(environment: .production)
    builder.text = "db.orders.deleteMany({ status: 'failed' });\nprint('deleted')"
    builder.run()
    try await waitWhile { builder.scriptGate?.pending == nil }
    let pending = try #require(builder.scriptGate?.pending)
    #expect(pending.summary.affectedCount == 48 && pending.requiredTyping != nil)
    builder.scriptGate?.cancel()
    try await waitWhile { builder.isRunning }
    #expect(builder.console.contains { $0.kind == .error && $0.text.contains("cancelled") })

    // Confirming lets it run.
    builder.run()
    try await waitWhile { builder.scriptGate?.pending == nil }
    let typing = builder.scriptGate?.pending?.requiredTyping
    #expect(await builder.scriptGate?.confirm(typed: typing) == true)
    try await waitWhile { builder.isRunning }
    #expect(builder.console.contains { $0.kind == .output && $0.text == "deleted" })
    let client = try #require(workspace.client(for: builder.target.connectionID!))
    #expect(
        try await client.count(
            ["status": "failed"], in: MongoNamespace(database: "qa_shop", collection: "orders"), maxTimeMS: 1_000) == 0)
}

@Test(
    "Run doesn't replace a running script: it would start again and repeat its first writes", .spec("QRY-10"),
    .timeLimit(.minutes(3)))
func runDoesNotRestartARunningScript() async throws {
    let (builder, _) = await scriptBuilder()
    builder.text = "db.orders.updateMany({ status: 'failed' }, { $inc: { retries: 1 } });\nprint('first')"
    builder.run()
    try await waitWhile { builder.scriptGate?.pending == nil }
    let gate = try #require(builder.scriptGate)

    // ⌘↩ again, with other text: the run in progress goes on, still waiting for its answer.
    builder.text = "print('second')"
    builder.run()
    #expect(builder.scriptGate === gate && gate.pending != nil && builder.isRunning)
    #expect(await gate.confirm() == true)
    try await waitWhile { builder.isRunning }
    let printed = builder.console.filter { $0.kind == .output }.map(\.text)
    #expect(printed == ["first"])

    // Once it has finished, Run runs again.
    await builder.runAndWait()
    #expect(builder.console.filter { $0.kind == .output }.map(\.text).last == "second")
}

@Test("read-only connections refuse a script's writes", .spec("QRY-10"))
func scriptReadOnly() async {
    let (builder, _) = await scriptBuilder(readOnly: true)
    builder.text = "db.orders.insertOne({ a: 1 });\nprint('no')"
    await builder.runAndWait()
    #expect(builder.error?.message.contains("Line 1") == true)
    #expect(!builder.console.contains { $0.text == "no" })
}

@Test("cancelling a running script stops it", .spec("QRY-10"), .timeLimit(.minutes(3)))
func scriptCancel() async throws {
    let (builder, _) = await scriptBuilder()
    builder.text = "while (true) { db.users.findOne({}) }"
    builder.run()
    try await waitWhile { builder.console.isEmpty }
    builder.cancel()
    #expect(!builder.isRunning)
}

@Test("agents run the statement and target they sent, never the editor's text", .spec("QRY-10", "MCP-22"))
func agentsRunTheirStatement() async throws {
    let (builder, _) = await scriptBuilder()
    let target = builder.target
    // The user typed a script meanwhile; the agent's statement is what runs.
    builder.text = "db.orders.deleteMany({}); db.orders.find()"
    let statement = try QueryStatementParser.parse("db.orders.find({ status: 'paid' })")
    let (result, duration) = try await builder.runForAgent(statement, on: target)
    guard case .documents(let documents, _) = result else {
        Issue.record("\(result)")
        return
    }
    #expect(documents.allSatisfy { $0["status"] == "paid" } && duration != nil)
    #expect(builder.console.first?.kind == .call && builder.scriptOutcome == nil)
    #expect(builder.text == "db.orders.deleteMany({}); db.orders.find()")
}

@Test("agents can't run write pipelines or queries without a collection", .spec("QRY-10", "MCP-22"))
func agentRefusals() async throws {
    let (builder, _) = await scriptBuilder()
    let target = builder.target
    let write = try QueryStatementParser.parse("db.orders.aggregate([{ $out: 'copy' }])")
    await #expect(throws: QueryBuilderModel.AgentRunFailure.self) { try await builder.runForAgent(write, on: target) }
    #expect(builder.scriptGate == nil && builder.console.isEmpty)
    let bare = try QueryStatementParser.parse("{ status: 'paid' }")
    do {
        _ = try await builder.runForAgent(bare, on: target)
        Issue.record("ran without a collection")
    } catch {
        #expect(error == .refused("Choose a collection, or name one in the query: db.<collection>.find(…)."))
    }
    var nowhere = target
    nowhere.connectionID = UUID()
    let find = try QueryStatementParser.parse("db.orders.find()")
    do {
        _ = try await builder.runForAgent(find, on: nowhere)
        Issue.record("ran on an unknown connection")
    } catch {
        guard case .refused = error else {
            Issue.record("\(error)")
            return
        }
    }
}

@Test("a new run waits for the previous one to finish, and only the newest shows", .spec("QRY-10"))
func runsDontInterleave() async {
    let (builder, _) = await scriptBuilder()
    builder.text = "for (let i = 0; i < 50; i++) db.users.findOne({});\nprint('first')"
    builder.run()
    builder.text = "print('second')"
    await builder.runAndWait()
    #expect(!builder.isRunning)
    #expect(builder.console.contains { $0.text == "second" })
    #expect(!builder.console.contains { $0.text == "first" })
    #expect(builder.console.last?.text.hasPrefix("Finished in") == true)
    // Cancelling after a run finished leaves it alone.
    builder.cancel()
    #expect(builder.scriptOutcome != .cancelled)
}

@Test(
    "a script's first write to each collection asks, even where it wouldn't", .spec("QRY-10"), .timeLimit(.minutes(3)))
func firstWritePerCollectionAsks() async throws {
    let (builder, _) = await scriptBuilder()
    builder.text = """
        db.users.insertOne({ n: 1 });
        db.users.insertOne({ n: 2 });
        db.orders.insertOne({ n: 3 });
        print('done')
        """
    builder.run()
    try await waitWhile { builder.scriptGate?.pending == nil }
    #expect(builder.scriptGate?.pending?.summary.namespace?.collection == "users")
    await builder.scriptGate?.confirm()
    // The second insert into users runs without asking; orders asks.
    try await waitWhile { builder.scriptGate?.pending == nil }
    #expect(builder.scriptGate?.pending?.summary.namespace?.collection == "orders")
    await builder.scriptGate?.confirm()
    try await waitWhile { builder.isRunning }
    #expect(builder.console.contains { $0.text == "done" })
    #expect(builder.console.filter { $0.kind == .info && $0.text.hasSuffix(": inserted 1") }.count == 3)
}

@Test(
    "cancelling a single write pipeline's confirmation says so without mentioning scripts", .spec("QRY-09"),
    .timeLimit(.minutes(3)))
func pipelineDeclinedWording() async throws {
    let (builder, _) = await scriptBuilder()
    builder.target.collection = "orders"
    builder.text = "db.orders.aggregate([{ $match: {} }, { $out: 'copy' }])"
    builder.run()
    try await waitWhile { builder.scriptGate?.pending == nil }
    builder.scriptGate?.cancel()
    try await waitWhile { builder.isRunning }
    #expect(builder.error?.message == "The pipeline didn't run: the write was cancelled.")

    builder.run()
    try await waitWhile { builder.scriptGate?.pending == nil }
    builder.cancel()
    #expect(!builder.isRunning && builder.result == .idle)
}

@Test("script values map onto result kinds", .spec("QRY-10"))
func scriptValueMapping() {
    #expect(QueryBuilderModel.queryResultForTesting(.document(["a": 1])) == .documents([["a": 1]], hasMore: false))
    #expect(
        QueryBuilderModel.queryResultForTesting(.array(BSONDocument(array: [.document(["a": 1])])))
            == .documents([["a": 1]], hasMore: false))
    #expect(
        QueryBuilderModel.queryResultForTesting(.array(BSONDocument(array: [1, "x"])))
            == .values([1, "x"], hasMore: false))
    #expect(QueryBuilderModel.queryResultForTesting(.array(BSONDocument(array: []))) == .values([], hasMore: false))
    #expect(QueryBuilderModel.queryResultForTesting(.int64(9)) == .count(9))
    #expect(QueryBuilderModel.queryResultForTesting("text") == .values(["text"], hasMore: false))
    // A huge returned array shows its first 1,000 items.
    let many = BSONDocument(array: (0..<1_500).map { BSONValue.int32(Int32($0)) })
    guard case .values(let values, true) = QueryBuilderModel.queryResultForTesting(.array(many)) else {
        Issue.record("not capped")
        return
    }
    #expect(values.count == 1_000)
}

@Test("a capped script value says 'first N' and offers no Show More", .spec("QRY-10"))
func cappedScriptValue() async {
    let (builder, _) = await scriptBuilder()
    builder.text = "const a = [];\nfor (let i = 0; i < 1500; i++) a.push(i);\na"
    await builder.runAndWait()
    guard case .loaded(.values(let values, true)) = builder.result else {
        Issue.record("\(builder.result)")
        return
    }
    #expect(values.count == 1_000 && builder.status.hasPrefix("first "))
    #expect(!builder.hasMore)
}

@Test(
    "the status bar says how a script ended when it left nothing in Results", .spec("QRY-10"), .timeLimit(.minutes(3)))
func scriptOutcomeStatus() async throws {
    let (builder, _) = await scriptBuilder()
    #expect(builder.status.isEmpty && !builder.hasOutput)
    builder.text = "print('only prints');\nundefined"
    await builder.runAndWait()
    #expect(builder.status.hasPrefix("Script finished · ") && builder.hasOutput)
    builder.text = "print(1);\nnope()"
    await builder.runAndWait()
    #expect(builder.status == "Script stopped with an error")
    builder.text = "while (true) { db.users.findOne({}) }"
    builder.run()
    try await waitWhile { !builder.console.contains(where: { $0.text.contains("qa_shop.users") }) }
    builder.cancel()
    #expect(builder.status == "Script cancelled")
    #expect(builder.console.filter { $0.text == "Cancelled." }.count == 1)
}

@Test("a write's result is what the Results tab shows after it", .spec("QRY-10"), .timeLimit(.minutes(3)))
func scriptWriteResult() async throws {
    let (builder, _) = await scriptBuilder()
    builder.text = "db.users.countDocuments({});\ndb.users.insertOne({ n: 1 })"
    builder.run()
    try await waitWhile { builder.scriptGate?.pending == nil }
    await builder.scriptGate?.confirm()
    try await waitWhile { builder.isRunning }
    guard case .loaded(.documents(let documents, _)) = builder.result else {
        Issue.record("\(builder.result)")
        return
    }
    #expect(documents.first?["acknowledged"] == true)
}

@Test("the console keeps the newest lines and stops listing database calls after a while", .spec("QRY-10"))
func consoleLimits() async {
    let (builder, _) = await scriptBuilder()
    builder.text = "for (let i = 0; i < 6000; i++) print('line', i);\nundefined"
    await builder.runAndWait()
    #expect(builder.console.first?.text.hasSuffix(" earlier lines aren't shown.") == true)
    #expect(builder.console.first?.kind == .warning)
    #expect(builder.console.last?.text.hasPrefix("Finished in") == true)
    #expect(builder.console.contains { $0.text == "line 5999" })

    builder.text = "for (let i = 0; i < 300; i++) db.users.findOne({});\nprint('end')"
    await builder.runAndWait()
    let calls = builder.console.filter { $0.kind == .call && $0.text.contains("qa_shop.users") }
    #expect(calls.count == 200)
    #expect(builder.console.contains { $0.text.hasPrefix("Further database calls aren't listed") })
    #expect(builder.console.contains { $0.text == "end" })
}

@Test("Copy takes the whole console as plain text, warnings and errors marked", .spec("QRY-10"))
func consoleAsText() async {
    let (builder, _) = await scriptBuilder()
    #expect(builder.consoleText.isEmpty)
    builder.text = "print('a', 1);\nconsole.warn('careful');\nprintjson({ b: 2 });\nnope()"
    await builder.runAndWait()
    let lines = builder.consoleText.components(separatedBy: "\n")
        .filter { !$0.hasPrefix("Warning: A cancelled script") }  // a parallel test's transient warning
    #expect(lines.first == "a 1")
    #expect(lines.contains("Warning: careful"))
    #expect(lines.contains { $0.contains("b: 2") })
    #expect(lines.last?.hasPrefix("Error: Line 4: ReferenceError") == true)
}
