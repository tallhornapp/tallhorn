import BSONCore
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

private let ns = MongoNamespace(database: "qa_shop", collection: "orders")

private func makeModel() async throws -> (ExplainModel, ScriptedDatabaseConnector) {
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    return (ExplainModel(namespace: ns, client: client, locale: Locale(identifier: "en_US")), connector)
}

private let indexExplain: BSONDocument = [
    "queryPlanner": [
        "winningPlan": [
            "stage": "FETCH", "inputStage": ["stage": "IXSCAN", "indexName": "a_1", "keyPattern": ["a": 1]],
        ],
        "rejectedPlans": .array(BSONDocument(array: [["stage": "COLLSCAN"]])),
    ],
    "executionStats": ["nReturned": 3, "totalKeysExamined": 3, "totalDocsExamined": 3, "executionTimeMillis": 2],
]

@Test("explaining a find shows the summary and keeps the raw output", .spec("EXP-01"))
func explainFind() async throws {
    let (model, connector) = try await makeModel()
    #expect(model.summary == .idle && model.rawJSON.isEmpty && model.target == nil)
    await model.rerun()  // nothing to re-run yet
    #expect(connector.calls.explains.isEmpty)

    await model.explain(CompiledQuery(filter: ["status": "paid"], sort: ["n": -1], limit: 12, skip: 3))
    #expect(
        connector.calls.explains == [
            .find(FindQuery(filter: ["status": "paid"], sort: ["n": -1], skip: 3, limit: 12))
        ])
    let summary = try #require(model.summary.value)
    #expect(summary.access == .collectionScan)  // the in-memory fake scans
    #expect(summary.hasExecutionStats)
    #expect(model.raw?["queryPlanner"] != nil)
    #expect(model.rawJSON.contains("COLLSCAN"))
    #expect(!model.isRunning && !model.wasCancelled)

    await model.explain(CompiledQuery())
    #expect(connector.calls.explains.last == .find(FindQuery(limit: 0)))  // no limit: the whole query
}

@Test("explaining a pipeline, then re-running after the plan changed", .spec("EXP-01"))
func explainPipelineAndRerun() async throws {
    let (model, connector) = try await makeModel()
    await model.explain(pipeline: [["$match": ["status": "paid"]]], allowDiskUse: true)
    #expect(connector.calls.explains == [.aggregate([["$match": ["status": "paid"]]], allowDiskUse: true)])
    #expect(model.summary.value?.access == .collectionScan)

    connector.setExplainResult(indexExplain)  // e.g. an index was created meanwhile
    await model.rerun()
    #expect(connector.calls.explains.count == 2)
    let summary = try #require(model.summary.value)
    #expect(summary.planDescription == "IXSCAN {a: 1}")
    #expect(summary.rejectedPlanCount == 1)
    #expect(model.raw == indexExplain)
}

@Test("a failed explain becomes a Problem", .spec("EXP-01"))
func explainFailure() async throws {
    let (model, connector) = try await makeModel()
    connector.failExplain(with: Problem(title: "Not authorized", message: "explain denied"))
    await model.explain(.find(FindQuery()))
    #expect(model.summary.problem?.title == "Not authorized")
}

@Test("cancelling keeps the previous summary; with none it goes back to idle", .spec("EXP-01"))
func explainCancel() async throws {
    let (model, connector) = try await makeModel()
    connector.holdNextExplain()
    let first = Task { await model.explain(.find(FindQuery())) }
    try await waitWhile { !connector.isHoldingExplain }
    #expect(model.isRunning)
    model.cancel()
    await first.value
    #expect(model.summary == .idle && model.wasCancelled)

    await model.explain(.find(FindQuery()))
    let previous = try #require(model.summary.value)
    connector.holdNextExplain()
    let second = Task { await model.rerun() }
    try await waitWhile { !connector.isHoldingExplain }
    model.cancel()
    await second.value
    #expect(model.summary == .loaded(previous) && model.wasCancelled)
}

@Test("only the latest explain updates the panel", .spec("EXP-01"))
func explainStaleResponses() async throws {
    let (model, connector) = try await makeModel()
    connector.holdNextExplain()
    connector.failExplain(with: Problem(title: "stale", message: ""))
    let slow = Task { await model.explain(.find(FindQuery(filter: ["a": 1]))) }
    try await waitWhile { !connector.isHoldingExplain }
    connector.failExplain(with: nil)
    connector.setExplainResult(indexExplain)
    await model.explain(pipeline: [])  // newer; finishes first and cancels the slow one
    connector.releaseExplain()
    await slow.value
    #expect(model.summary.value?.planDescription == "IXSCAN {a: 1}")
    #expect(model.target == .aggregate([], allowDiskUse: false))
}
