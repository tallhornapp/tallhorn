import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteTestSupport
import Testing

private let orders = MongoNamespace(database: "qa_shop", collection: "orders")

@Test("a pipeline from a link is filled in without running previews; saved text still previews", .spec("MCP-15"))
func linkedPipelinesDontRun() async throws {
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let clock = TestClock()
    let model = AggregationModel(
        namespace: orders, client: client, draft: PipelineDraft(), connection: ConnectionSafetyFlags(),
        resultLimit: 1_000, clock: clock)
    #expect(model.open(pipelineText: #"[{ $match: { status: "paid" } }]"#, runsPreviews: false))
    #expect(model.draft.stages.count == 1)
    clock.advance(by: .seconds(5))
    for _ in 0..<50 { await Task.yield() }
    #expect(connector.calls.aggregates.isEmpty)

    // History and the app's own text keep the usual auto preview.
    #expect(model.open(pipelineText: #"[{ $match: { status: "paid" } }]"#))
    await clock.waitForSleepers()
    clock.advance(by: .seconds(5))
    for _ in 0..<200 where connector.calls.aggregates.isEmpty { await Task.yield() }
    #expect(!connector.calls.aggregates.isEmpty)
}

@Test("a second prefill link while one is waiting doesn't replace it", .spec("MCP-15"))
func onePrefillAtATime() async throws {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h")
    let workspace = WorkspaceModel(connections: [profile], connector: ScriptedDatabaseConnector())
    let namespace = try BisonNamespace(connectionID: profile.id, database: "qa_shop", collection: "orders")
    await workspace.open(
        try BisonURL.prefillQuery(QueryPrefill(namespace: namespace, draft: QueryDraft(filter: "{ a: 1 }"))))
    let first = try #require(workspace.pendingLink)
    await workspace.open(
        try BisonURL.prefillQuery(QueryPrefill(namespace: namespace, draft: QueryDraft(filter: "{ b: 2 }"))))
    #expect(workspace.pendingLink?.id == first.id && workspace.pendingLink?.text == "filter: { a: 1 }")
}
