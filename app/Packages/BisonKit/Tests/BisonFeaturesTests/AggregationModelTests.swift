import BSONCore
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

private let ns = MongoNamespace(database: "qa_shop", collection: "orders")

private func makeModel(
    _ stages: [PipelineStage] = [], connector: ScriptedDatabaseConnector = ScriptedDatabaseConnector(),
    connection: ConnectionSafetyFlags = ConnectionSafetyFlags(), resultLimit: Int = 1_000,
    clock: TestClock = TestClock()
) async throws -> (AggregationModel, ScriptedDatabaseConnector) {
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = AggregationModel(
        namespace: ns, client: client, draft: PipelineDraft(stages: stages), connection: connection,
        resultLimit: resultLimit, clock: clock)
    return (model, connector)
}

private func stage(_ op: String, _ body: String, enabled: Bool = true) -> PipelineStage {
    PipelineStage(operator: op, body: body, isEnabled: enabled)
}

private func operators(_ pipeline: [BSONDocument]) -> [String] {
    pipeline.map { $0.keys.first ?? "" }
}

// MARK: - Previews (AGG-02, AGG-03)

@Test("edits preview every enabled stage once, after the debounce", .spec("AGG-02"))
func debouncedPreview() async throws {
    let clock = TestClock()
    let (model, connector) = try await makeModel(
        [
            stage("$match", "{ status: 'paid' }"), stage("$skip", "1", enabled: false),
            stage("$project", "{ status: 1 }"),
        ],
        clock: clock)
    let ids = model.draft.stages.map(\.id)
    model.setBody("{ status: 'new' }", for: ids[0])
    await clock.waitForSleepers()
    model.setBody("{ status: 'paid' }", for: ids[0])
    model.setBody("{ status: 'paid' }", for: ids[0])  // unchanged: no new pass
    await clock.waitForSleepers()
    clock.advance(by: AggregationModel.defaultDebounce - .milliseconds(1))
    #expect(connector.calls.aggregates.isEmpty)

    clock.advance(by: .milliseconds(1))
    await model.waitForPendingPreview()
    #expect(connector.calls.aggregates.map(operators) == [["$match", "$limit"], ["$match", "$limit", "$project"]])
    #expect(connector.calls.aggregateOptions.map(\.limit) == [20, 20])
    let first = try #require(model.previews[ids[0]]?.result.value)
    #expect(first.count == 20 && first.allSatisfy { $0["status"] == "paid" })
    #expect(model.previews[ids[0]]?.duration == .zero)
    #expect(model.previews[ids[1]] == nil)  // disabled
    #expect(model.previews[ids[2]]?.result.value?.first?.keys == ["_id", "status"])
}

@Test("only stages whose preview pipeline changed run again", .spec("AGG-02"))
func unchangedStagesAreCached() async throws {
    let clock = TestClock()
    let (model, connector) = try await makeModel(
        [stage("$match", "{}"), stage("$limit", "5"), stage("$count", "'n'")], clock: clock)
    await model.refreshPreviews()
    #expect(connector.calls.aggregates.count == 3)

    model.setBody("3", for: model.draft.stages[1].id)
    await clock.waitForSleepers()
    clock.advance(by: AggregationModel.defaultDebounce)
    await model.waitForPendingPreview()
    #expect(connector.calls.aggregates.count == 5)
    #expect(model.previews[model.draft.stages[2].id]?.result.value == [["n": .int32(3)]])

    model.previewOptions.mode = .sample  // a new sampler invalidates every preview
    model.previewOptions.mode = .sample
    await clock.waitForSleepers()
    clock.advance(by: AggregationModel.defaultDebounce)
    await model.waitForPendingPreview()
    #expect(connector.calls.aggregates.count == 8)
    #expect(connector.calls.aggregates.last?[1] == ["$sample": .document(["size": .int32(20)])])
}

@Test("a newer edit cancels the running preview and its result is dropped", .spec("AGG-02"))
func stalePreviewDropped() async throws {
    let clock = TestClock()
    let (model, connector) = try await makeModel([stage("$match", "{ status: 'new' }")], clock: clock)
    let id = try #require(model.draft.stages.first?.id)
    connector.holdNextAggregate()
    let slow = Task { await model.refreshPreviews() }
    try await waitWhile { !connector.isHoldingAggregate }
    #expect(model.previews[id]?.result.isLoading == true)

    model.setBody("{ status: 'paid' }", for: id)  // cancels the held preview
    await slow.value
    await clock.waitForSleepers()
    clock.advance(by: AggregationModel.defaultDebounce)
    await model.waitForPendingPreview()
    #expect(model.previews[id]?.result.value?.first?["status"] == "paid")
    #expect(connector.calls.aggregates.count == 2)
}

@Test("cancelling previews resets unfinished ones; turning auto preview off stops scheduling", .spec("AGG-02"))
func cancelAndAutoPreview() async throws {
    let clock = TestClock()
    let (model, connector) = try await makeModel([stage("$match", "{}")], clock: clock)
    let id = try #require(model.draft.stages.first?.id)
    connector.holdNextAggregate()
    let running = Task { await model.refreshPreviews() }
    try await waitWhile { !connector.isHoldingAggregate }
    model.cancelPreviews()
    await running.value
    #expect(model.previews[id].map { if case .idle = $0.result { true } else { false } } == true)

    model.isAutoPreviewEnabled = false
    model.isAutoPreviewEnabled = false
    model.setBody("{ a: 1 }", for: id)
    #expect(clock.pendingSleepCount == 0)
    model.isAutoPreviewEnabled = true  // catches up
    await clock.waitForSleepers()
    clock.advance(by: AggregationModel.defaultDebounce)
    await model.waitForPendingPreview()
    #expect(model.previews[id]?.result.value?.isEmpty == true)
}

@Test("a stage with an error blocks its own and later previews, not earlier ones", .spec("AGG-02"))
func previewErrors() async throws {
    let (model, connector) = try await makeModel([
        stage("$match", "{}"), stage("$project", "{ a: }"), stage("$limit", "1"), stage("$sort", "{", enabled: false),
    ])
    await model.refreshPreviews()
    let ids = model.draft.stages.map(\.id)
    #expect(model.previews[ids[0]]?.result.value?.count == 20)
    #expect(model.previews[ids[1]]?.result.problem?.title == "This stage has an error")
    #expect(model.previews[ids[2]]?.result.problem?.message.contains("stage 2") == true)
    #expect(Set(model.stageErrors.keys) == [ids[1], ids[3]])
    #expect(model.stageErrors[ids[1]]?.range == 5..<6)
    #expect(connector.calls.aggregates.count == 1)

    connector.failAggregate(with: Problem(title: "Not authorized", message: "aggregate denied"))
    model.setBody("{ a: 1 }", for: ids[1])
    await model.refreshPreviews()
    #expect(model.previews[ids[1]]?.result.problem?.title == "Not authorized")
    #expect(model.previews[ids[0]]?.result.value != nil)  // cached, not re-run
}

@Test("$out and $merge are skipped in previews and reported", .spec("AGG-03"))
func previewSkipsWrites() async throws {
    let (model, connector) = try await makeModel([stage("$match", "{}"), stage("$out", "'copy'")])
    await model.refreshPreviews()
    let out = try #require(model.previews[model.draft.stages[1].id])
    #expect(out.skippedWriteStages == ["$out"])
    #expect(out.result.value?.count == 20)
    #expect(connector.calls.aggregates.allSatisfy { !operators($0).contains("$out") })
    #expect(connector.documents(in: MongoNamespace(database: "qa_shop", collection: "copy")).isEmpty)
}

// MARK: - Editing (AGG-01)

@Test("adding, removing, moving and toggling stages keeps a sensible selection", .spec("AGG-01"))
func editingIntents() async throws {
    let clock = TestClock()
    let (model, _) = try await makeModel(clock: clock)
    #expect(model.selectedStageID == nil)
    let match = model.addStage()
    let limit = model.addStage("$limit")
    let sort = model.addStage("$sort", after: match)
    #expect(model.draft.stages.map(\.operator) == ["$match", "$sort", "$limit"])
    #expect(model.selectedStageID == sort && model.stage(limit)?.body == "10")

    model.moveStages(fromOffsets: [2], toOffset: 0)
    #expect(model.draft.stages.map(\.id) == [limit, match, sort])
    model.setOperator("$skip", for: limit)
    model.setOperator("$skip", for: limit)
    model.setEnabled(false, for: match)
    model.setEnabled(false, for: match)
    #expect(model.stage(limit)?.operator == "$skip" && model.stage(match)?.isEnabled == false)
    #expect(!model.writesToCollection)
    model.setOperator("$merge", for: sort)
    #expect(model.writesToCollection)

    model.removeStage(sort)  // selected and last: the new last is selected
    #expect(model.selectedStageID == match)
    model.selectedStageID = limit
    model.removeStage(match)
    #expect(model.selectedStageID == limit)
    model.removeStage(UUID())
    model.removeStage(limit)
    #expect(model.selectedStageID == nil && model.draft.stages.isEmpty)
    await model.refreshPreviews()
    #expect(model.previews.isEmpty)
}

// MARK: - Full run (AGG-03, AGG-04)

@Test("a read-only pipeline runs at once, with allowDiskUse, and reports to history", .spec("AGG-04"))
func runFull() async throws {
    let (model, connector) = try await makeModel([stage("$match", "{ status: 'paid' }")], resultLimit: 10)
    var started: [String] = []
    var completed: [(String, Int)] = []
    model.onRun = { started.append($0) }
    model.onRunFinished = { completed.append(($0, $1?.documents.count ?? -1)) }
    await model.runFull(allowDiskUse: true)
    let result = try #require(model.results.value)
    #expect(result.documents.count == 10 && result.isTruncated && result.writeTargets.isEmpty)
    #expect(connector.calls.aggregates == [[["$match": .document(["status": "paid"])]]])
    #expect(connector.calls.aggregateOptions.first?.allowDiskUse == true)
    #expect(connector.calls.aggregateOptions.first?.limit == 11)
    #expect(started == [model.draft.rawText] && completed.map(\.1) == [10])
    #expect(model.gate.pending == nil)

    model.setBody("{ status: 'nope' }", for: model.draft.stages[0].id)
    await model.runFull()
    #expect(model.results.value?.documents.isEmpty == true && model.results.value?.isTruncated == false)
}

@Test("$out asks for confirmation and runs only once confirmed", .spec("AGG-03", "AGG-04"))
func runWithWriteStageConfirms() async throws {
    let (model, connector) = try await makeModel([stage("$match", "{}"), stage("$out", "'copy'")])
    var started = 0
    model.onRun = { _ in started += 1 }
    await model.runFull()
    let pending = try #require(model.gate.pending)
    #expect(pending.requiredTyping == nil)
    #expect(connector.calls.aggregates.isEmpty && started == 0)
    #expect(!model.results.isLoading)

    await model.gate.confirm()
    #expect(connector.calls.aggregates.count == 1 && started == 1)
    #expect(
        model.results.value?.writeTargets.first?.namespace == MongoNamespace(database: "qa_shop", collection: "copy"))

    await model.runFull()
    model.gate.cancel()
    #expect(connector.calls.aggregates.count == 1)
}

@Test("production needs typed confirmation; read-only connections refuse", .spec("AGG-03"))
func writeStagePolicies() async throws {
    let (production, _) = try await makeModel(
        [stage("$merge", "{ into: 'copy' }")], connection: ConnectionSafetyFlags(environment: .production))
    await production.runFull()
    #expect(production.gate.pending?.requiredTyping != nil)

    let (readOnly, connector) = try await makeModel(
        [stage("$out", "'copy'")], connection: ConnectionSafetyFlags(isReadOnly: true))
    await readOnly.runFull()
    #expect(readOnly.gate.pending == nil && readOnly.gate.problem != nil)
    #expect(connector.calls.aggregates.isEmpty)
}

@Test("a pipeline with errors doesn't run; a failed run shows the server's problem", .spec("AGG-04"))
func runErrors() async throws {
    let (model, connector) = try await makeModel([stage("$match", "{ a: }"), stage("$limit", "")])
    await model.runFull()
    #expect(model.results.problem?.title == "The pipeline has errors")
    #expect(model.stageErrors.count == 2 && connector.calls.aggregates.isEmpty)

    model.setBody("{}", for: model.draft.stages[0].id)
    model.setBody("1", for: model.draft.stages[1].id)
    connector.failAggregate(with: Problem(title: "Exceeded memory", message: "use allowDiskUse"))
    await model.runFull()
    #expect(model.results.problem?.title == "Exceeded memory")
}

@Test("cancelling a run keeps the previous results", .spec("AGG-04"))
func cancelRun() async throws {
    let (model, connector) = try await makeModel([stage("$limit", "2")])
    connector.holdNextAggregate()
    var running = Task { await model.runFull() }
    try await waitWhile { !connector.isHoldingAggregate }
    #expect(model.results.isLoading)
    model.cancelRun()
    await running.value
    #expect(model.wasCancelled && model.results.problem?.title == "Aggregation cancelled")

    await model.runFull()
    #expect(model.results.value?.documents.count == 2 && !model.wasCancelled)
    connector.holdNextAggregate()
    running = Task { await model.runFull() }
    try await waitWhile { !connector.isHoldingAggregate }
    model.cancelRun()
    await running.value
    #expect(model.wasCancelled && model.results.value?.documents.count == 2)
}

@Test("a newer run supersedes a slower one")
func staleRunDropped() async throws {
    let (model, connector) = try await makeModel([stage("$limit", "2")])
    connector.holdNextAggregate()
    connector.failAggregate(with: Problem(title: "old", message: ""))
    let slow = Task { await model.runFull() }
    try await waitWhile { !connector.isHoldingAggregate }
    connector.failAggregate(with: nil)
    await model.runFull()
    await slow.value
    #expect(model.results.value?.documents.count == 2)
}

// MARK: - Raw mode (AGG-07)

@Test("raw mode switches both ways and refuses text that doesn't parse", .spec("AGG-07"))
func rawModeRoundTrip() async throws {
    let clock = TestClock()
    let (model, _) = try await makeModel(
        [stage("$match", "{ status: 'paid' }"), stage("$limit", "5", enabled: false)], clock: clock)
    let ids = model.draft.stages.map(\.id)
    model.selectedStageID = ids[1]
    #expect(model.setRawMode(true) && model.isRawMode)
    #expect(model.setRawMode(true))
    #expect(model.rawText == model.draft.rawText)
    #expect(clock.pendingSleepCount == 0)

    model.rawText = "[{ $match: { status: 'paid' } }, { $count: }]"
    #expect(!model.setRawMode(false))
    #expect(model.isRawMode && model.rawError?.range.lowerBound == 43)

    model.rawText = "[{ $match: { status: 'new' } }, // { $limit: 5 },\n { $count: 'n' }]"
    #expect(model.setRawMode(false) && !model.isRawMode && model.rawError == nil)
    #expect(model.draft.stages.map(\.operator) == ["$match", "$limit", "$count"])
    #expect(model.draft.stages.map(\.isEnabled) == [true, false, true])
    #expect(Array(model.draft.stages.map(\.id).prefix(2)) == ids)  // ids kept by position
    #expect(model.selectedStageID == ids[1])
    await clock.waitForSleepers()  // leaving raw mode schedules a preview
    #expect(model.setRawMode(false))
}

@Test("switching to raw text and back keeps disabled stages whose body doesn't parse", .spec("AGG-07"))
func rawModeKeepsBrokenDisabledStages() async throws {
    let (model, _) = try await makeModel([
        stage("$match", "{}"), stage("$project", "{ a: }", enabled: false), stage("$sort", "{ b:", enabled: false),
        stage("$limit", "5"),
    ])
    let before = model.draft.stages
    #expect(model.setRawMode(true))
    #expect(model.setRawMode(false) && !model.isRawMode)
    #expect(model.draft.stages == before)  // operators, bodies, flags and (by position) ids

    // Running from raw text keeps them too.
    #expect(model.setRawMode(true))
    await model.runFull()
    #expect(model.draft.stages == before && model.results.value?.documents.count == 5)
}

@Test("with auto preview off, an edit while previews load leaves no preview loading", .spec("AGG-02"))
func editWhilePreviewingWithAutoPreviewOff() async throws {
    let (model, connector) = try await makeModel([stage("$match", "{}"), stage("$limit", "2")])
    model.isAutoPreviewEnabled = false
    let ids = model.draft.stages.map(\.id)
    connector.holdNextAggregate()
    let running = Task { await model.refreshPreviews() }
    try await waitWhile { !connector.isHoldingAggregate }
    #expect(model.previews[ids[0]]?.result.isLoading == true)

    model.setBody("{ a: 1 }", for: ids[0])
    await running.value
    #expect(model.previews.values.allSatisfy { !$0.result.isLoading })
    #expect(connector.calls.aggregates.count == 1)  // the edit didn't start another preview
}

@Test("running from raw mode parses the text first", .spec("AGG-07", "AGG-04"))
func runFromRawMode() async throws {
    let (model, connector) = try await makeModel([stage("$limit", "1")])
    model.setRawMode(true)
    model.rawText = "[{ $limit: }]"
    await model.runFull()
    #expect(model.rawError != nil && connector.calls.aggregates.isEmpty)
    model.rawText = "[{ $limit: 3 }]"
    await model.runFull()
    #expect(model.isRawMode && model.results.value?.documents.count == 3)
}

@Test("opening saved pipeline text replaces the stages, or shows it raw when broken", .spec("AGG-07"))
func openPipelineText() async throws {
    let (model, _) = try await makeModel([stage("$limit", "1")])
    #expect(model.open(pipelineText: "[{ $skip: 1 }, { $limit: 2 }]"))
    #expect(model.draft.stages.map(\.operator) == ["$skip", "$limit"] && !model.isRawMode)
    #expect(model.selectedStageID == model.draft.stages.first?.id)
    #expect(!model.open(pipelineText: "[{ $skip: }"))
    #expect(model.isRawMode && model.rawText == "[{ $skip: }" && model.rawError != nil)
    #expect(model.draft.stages.map(\.operator) == ["$skip", "$limit"])  // unchanged
}

// MARK: - Autocomplete

@Test("stage bodies complete field names for $match, $sort and $project")
func stageSuggestions() async throws {
    let (model, connector) = try await makeModel([
        stage("$match", "{ sta }"), stage("$sort", "{ sta }"), stage("$set", "{ sta }"), stage("$limit", "1"),
    ])
    await model.loadSchemaIfNeeded()
    await model.loadSchemaIfNeeded()
    #expect(connector.calls.samples.count == 1)
    for id in model.draft.stages.prefix(3).map(\.id) {
        #expect(model.suggestions(forStage: id, text: "{ sta }", cursor: 5).map(\.label).contains("status"))
    }
    #expect(model.suggestions(forStage: model.draft.stages[3].id, text: "1", cursor: 1).isEmpty)
    #expect(model.suggestions(forStage: UUID(), text: "{ sta }", cursor: 5).isEmpty)
}

// QA F-M8-6: comments that are no stage were dropped without a word on switching to Stages.
@Test("switching to Stages first says which comment would be lost; switching again drops it", .spec("AGG-07"))
func commentLossIsSaid() async throws {
    let (model, _) = try await makeModel([stage("$match", "{}")])
    #expect(model.setRawMode(true))
    model.rawText = "[\n  // keep this note\n  { $limit: 5 }\n]"
    #expect(!model.setRawMode(false) && model.isRawMode)
    let error = try #require(model.rawError)
    #expect(error.message.hasPrefix("Stages keep only commented-out stages"))
    #expect(Array(model.rawText.utf16)[error.range].elementsEqual("// keep this note".utf16))
    #expect(model.draft.stages.map(\.operator) == ["$match"])  // nothing applied yet
    #expect(model.setRawMode(false) && !model.isRawMode)
    #expect(model.draft.stages.map(\.operator) == ["$limit"])
}

// QA F-M8-5: in Text mode the Run button said "Run" with a $out in the text.
@Test("the Run title follows a write stage typed in Text mode", .spec("AGG-03", "AGG-07"))
func textModeWrites() async throws {
    let (model, _) = try await makeModel([stage("$match", "{}")])
    #expect(!model.writesToCollection)
    #expect(model.setRawMode(true))
    model.rawText = "[ { $match: {} }, { $out: 'copy' } ]"
    #expect(model.writesToCollection)
    model.rawText = "[ { $match: { "
    #expect(!model.writesToCollection)  // text that doesn't parse writes nothing
}

// MARK: - Write runs (AGG-03)

@MainActor
@Test(
    "a run that writes isn't replaced by another run, and cancelling it says the target may be partly written",
    .spec("AGG-03"), .timeLimit(.minutes(3)))
func writeRunsAreNeverCutShortSilently() async throws {
    let (model, connector) = try await makeModel([stage("$match", "{}"), stage("$merge", "{ into: 'totals' }")])
    connector.holdNextAggregate()
    await model.runFull()
    #expect(model.gate.pending != nil)  // a pipeline that writes asks first
    // Confirming runs the pipeline, which the fake holds.
    let running = Task { await model.gate.confirm() }
    try await waitWhile { !connector.isHoldingAggregate }
    #expect(model.isRunningWrite)

    await model.runFull()  // ⌘↩ again while $merge runs: refused, not a cancel-and-restart
    #expect(connector.calls.aggregates.count == 1)
    #expect(model.gate.pending == nil)

    model.cancelRun()
    connector.releaseAggregate()
    _ = await running.value
    #expect(!model.isRunningWrite)
    guard case .failed(let problem) = model.results else {
        Issue.record("a stopped write run explains itself")
        return
    }
    #expect(problem.message.contains("qa_shop.totals"))
}

@MainActor
@Test(
    "explain leaves out the stages that write, so explaining a pipeline never writes", .spec("AGG-03", "EXP-01"),
    .timeLimit(.minutes(3)))
func explainNeverSendsWriteStages() async throws {
    let (model, connector) = try await makeModel([stage("$match", "{ status: 'paid' }"), stage("$out", "'paid'")])
    await model.explainPipeline()
    let explain = try #require(model.presentedExplain)
    #expect(explain.omittedWriteStages == ["$out"])
    guard case .aggregate(let sent, _)? = connector.calls.explains.last else {
        Issue.record("expected an aggregate explain")
        return
    }
    #expect(operators(sent) == ["$match"])
    #expect(connector.calls.aggregates.isEmpty && model.gate.pending == nil)
}
