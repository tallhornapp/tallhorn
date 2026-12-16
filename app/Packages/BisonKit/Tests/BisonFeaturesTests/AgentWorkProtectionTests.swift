import BSONCore
import BisonDomain
import BisonMCP
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

@testable import BisonFeatures

// Agents' app-control calls never cost the user work they haven't saved (H7): not by putting a collection away to make
// room, nor by replacing query text or pipeline stages the user hasn't run, nor by stopping what they're running.

private let orders = MongoNamespace(database: "qa_shop", collection: "orders")

private struct Setup {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h", agentLevel: .read)
    let connector = ScriptedDatabaseConnector()
    let store = InMemoryWorkspaceStateStore()
    let workspace: WorkspaceModel
    let controller: WorkspaceAppController

    init() {
        workspace = WorkspaceModel(connections: [profile], connector: connector, stateStore: store)
        controller = WorkspaceAppController(driver: WorkspaceAppDriver(workspace: workspace))
    }

    var id: String { profile.id.uuidString }

    @discardableResult
    func open(_ collection: String, view: CollectionView = .documents) async throws -> WorkspaceTab {
        _ = try await controller.openCollection(
            id, namespace: MongoNamespace(database: "qa_shop", collection: collection), view: view, activate: false)
        return try #require(workspace.activeTab)
    }
}

private func expectUnavailable(
    _ body: () async throws -> Void, sourceLocation: SourceLocation = #_sourceLocation
) async {
    do {
        try await body()
        Issue.record("expected the call to be refused", sourceLocation: sourceLocation)
    } catch {
        guard case .unavailable? = error as? AppControlError else {
            Issue.record("expected unavailable, got \(error)", sourceLocation: sourceLocation)
            return
        }
    }
}

// MARK: - Putting collections away (UI-03 cap)

@Test(
    "a collection holding unsaved work is never put away to make room: twenty more agent opens leave it as it was",
    .spec("UI-03", "MCP-37"))
func capKeepsUnsavedWork() async throws {
    let setup = Setup()
    // The user's oldest collection has a filter they typed and haven't run.
    let dirty = try await setup.open("orders")
    let documents = try #require(setup.workspace.documents(for: dirty))
    documents.draft.filter = "{ status: 'refunded' }"
    for index in 1..<WorkspaceModel.maxTabs { try await setup.open("c\(index)") }
    #expect(setup.workspace.tabs.count == WorkspaceModel.maxTabs && setup.workspace.tabs.last?.id == dirty.id)

    // Each new collection puts away the least recently used one that holds nothing of the user's.
    for index in 0..<WorkspaceModel.maxTabs { try await setup.open("more\(index)") }
    #expect(setup.workspace.tabs.count == WorkspaceModel.maxTabs)
    #expect(setup.workspace.tabs.contains { $0.id == dirty.id })
    #expect(setup.workspace.documents(for: dirty) === documents)
    #expect(documents.draft.filter == "{ status: 'refunded' }")
    // What's kept for relaunch still has the collection too.
    #expect(setup.store.load().tabs.contains { $0.id == dirty.id })
}

@Test(
    "when every collection Tallhorn could put away holds unsaved work, an agent can't open another; the user still can",
    .spec("UI-03", "MCP-37"))
func agentsCantOpenPastTheCap() async throws {
    let setup = Setup()
    var tabs: [WorkspaceTab] = []
    for index in 0..<WorkspaceModel.maxTabs {
        let tab = try await setup.open("c\(index)")
        try #require(setup.workspace.documents(for: tab)).draft.filter = "{ n: \(index) }"
        tabs.append(tab)
    }
    await expectUnavailable { _ = try await setup.open("one-more") }
    #expect(setup.workspace.tabs.count == WorkspaceModel.maxTabs)
    #expect(
        setup.workspace.wouldExceedTabCap(
            opening: .collection(connection: setup.profile.id, database: "qa_shop", collection: "x")))
    // A collection that's already open is no new tab.
    try await setup.open("c3")
    #expect(setup.workspace.activeTab?.id == tabs[3].id)
    // The user's own navigation goes ahead, above the cap, and puts nothing away.
    setup.workspace.selection = .collection(setup.profile.id, database: "qa_shop", name: "mine")
    #expect(setup.workspace.tabs.count == WorkspaceModel.maxTabs + 1)
    #expect(tabs.allSatisfy { tab in setup.workspace.tabs.contains { $0.id == tab.id } })
}

@Test(
    "nor one running a query or pipeline, waiting for a confirmation, editing a document or creating an index",
    .spec("UI-03", "MCP-37"), .timeLimit(.minutes(3)))
func capKeepsEveryKindOfWork() async throws {
    let setup = Setup()
    setup.connector.setDocuments([MongoNamespace(database: "qa_shop", collection: "edited"): [["_id": 1, "n": 15]]])
    // A query and a pipeline still running.
    let querying = try await setup.open("querying")
    let documents = try #require(setup.workspace.documents(for: querying))
    setup.connector.holdNextFind()
    let query = Task { await documents.run() }
    try await waitWhile { !setup.connector.isHoldingFind && !Task.isCancelled }
    let aggregating = try await setup.open("aggregating", view: .aggregation)
    let aggregation = try #require(setup.workspace.aggregation(for: aggregating))
    aggregation.isAutoPreviewEnabled = false
    _ = aggregation.open(pipelineText: "[{ $match: { status: 'paid' } }]")
    setup.workspace.rememberPipeline(aggregation.draft.rawText, for: aggregating.id)
    setup.connector.holdNextAggregate()
    let pipeline = Task { await aggregation.runFull() }
    try await waitWhile { !setup.connector.isHoldingAggregate && !Task.isCancelled }
    // A delete waiting for the user's confirmation.
    let confirming = try await setup.open("confirming")
    await try #require(setup.workspace.documents(for: confirming)).gate.request(
        .delete(orders, filter: ["status": "x"], multi: true)
    ) {}
    // A document with a change the user hasn't saved.
    let edited = try await setup.open("edited")
    let editedDocuments = try #require(setup.workspace.documents(for: edited))
    await editedDocuments.run()
    editedDocuments.edit(row: 0)
    let editor = try #require(editedDocuments.editor)
    let field = try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == "n" })
    editor.setPendingText("20", for: field)
    #expect(editor.hasUnsavedChanges)
    // A Create Index form.
    let indexing = try await setup.open("indexing", view: .indexes)
    try #require(setup.workspace.indexes(for: indexing)).beginCreate()
    let kept = [querying, aggregating, confirming, edited, indexing]

    for index in 0..<(WorkspaceModel.maxTabs * 2) { try await setup.open("c\(index)") }
    #expect(setup.workspace.tabs.count == WorkspaceModel.maxTabs)
    #expect(kept.allSatisfy { tab in setup.workspace.tabs.contains { $0.id == tab.id } })
    // What was running finishes and is seen.
    setup.connector.releaseFind()
    setup.connector.releaseAggregate()
    await query.value
    await pipeline.value
    #expect(!documents.wasCancelled && !aggregation.wasCancelled)
}

// MARK: - Query bar text (show_query, show_explain, show_document)

@Test(
    "show_query, show_explain and show_document don't replace query text the user hasn't run", .spec("MCP-37", "UI-03"))
func queryTextIsTheUsers() async throws {
    let setup = Setup()
    let tab = try await setup.open("orders")
    let documents = try #require(setup.workspace.documents(for: tab))
    #expect(!setup.workspace.hasUnsavedWork(inTab: tab.id))
    documents.draft = QueryDraft(filter: "{ mine: 1 }")
    #expect(setup.workspace.hasUnsavedWork(inTab: tab.id))
    let find = AppQuery.find(FindQuery(filter: ["status": "paid"]))
    await expectUnavailable {
        _ = try await setup.controller.showQuery(
            setup.id, namespace: orders, query: find, execute: true, activate: false)
    }
    await expectUnavailable {
        _ = try await setup.controller.showExplain(setup.id, namespace: orders, query: find, activate: false)
    }
    await expectUnavailable {
        _ = try await setup.controller.showDocument(setup.id, namespace: orders, id: .int32(1), activate: false)
    }
    #expect(documents.draft.filter == "{ mine: 1 }" && setup.connector.calls.finds.isEmpty)

    // Once it ran it's remembered, so an agent may replace it; text an agent put there is the agent's to replace.
    await documents.run()
    #expect(!setup.workspace.hasUnsavedWork(inTab: tab.id))
    _ = try await setup.controller.showQuery(setup.id, namespace: orders, query: find, execute: false, activate: false)
    #expect(documents.draft.filter != "{ mine: 1 }" && !setup.workspace.hasUnsavedWork(inTab: tab.id))
    let other = AppQuery.find(FindQuery(filter: ["status": "failed"]))
    _ = try await setup.controller.showQuery(setup.id, namespace: orders, query: other, execute: false, activate: false)
    // Edited by the user, it's theirs.
    documents.draft.filter += " "
    await expectUnavailable {
        _ = try await setup.controller.showQuery(
            setup.id, namespace: orders, query: find, execute: false, activate: false)
    }
}

@Test("an agent doesn't stop a query the user is running", .spec("MCP-37"), .timeLimit(.minutes(3)))
func runningQueryIsTheUsers() async throws {
    let setup = Setup()
    let tab = try await setup.open("orders")
    let documents = try #require(setup.workspace.documents(for: tab))
    documents.draft = QueryDraft(filter: "{ status: 'paid' }")
    setup.connector.holdNextFind()
    let running = Task { await documents.run() }
    try await waitWhile { !setup.connector.isHoldingFind }
    await expectUnavailable {
        _ = try await setup.controller.showQuery(
            setup.id, namespace: orders, query: .find(FindQuery(filter: ["a": 1])), execute: true, activate: false)
    }
    setup.connector.releaseFind()
    await running.value
    #expect(documents.applied.filter == ["status": "paid"] && !documents.wasCancelled)
}

@Test("an agent doesn't stop a count the user is running", .spec("MCP-37"), .timeLimit(.minutes(3)))
func runningCountIsTheUsers() async throws {
    let setup = Setup()
    let tab = try await setup.open("orders")
    let documents = try #require(setup.workspace.documents(for: tab))
    setup.connector.holdNextCount()
    let counting = Task { await documents.count() }
    try await waitWhile { !setup.connector.isHoldingCount && !Task.isCancelled }
    #expect(setup.workspace.isQueryBusy(inTab: tab.id))
    await expectUnavailable {
        _ = try await setup.controller.showQuery(
            setup.id, namespace: orders, query: .find(FindQuery(filter: ["a": 1])), execute: true, activate: false)
    }
    setup.connector.releaseCount()
    await counting.value
    #expect(documents.matchCount.value != nil && !setup.workspace.isQueryBusy(inTab: tab.id))
}

// MARK: - Pipeline stages (show_query, show_explain, open_pipeline_in_builder)

@Test(
    "show_query, show_explain and open_pipeline_in_builder don't replace stages the user hasn't run",
    .spec("MCP-37", "UI-03"))
func pipelineStagesAreTheUsers() async throws {
    let setup = Setup()
    let tab = try await setup.open("orders", view: .aggregation)
    let aggregation = try #require(setup.workspace.aggregation(for: tab))
    // No previews: their debounce would outlive the test (the workspace's models run on real time).
    aggregation.isAutoPreviewEnabled = false
    #expect(!setup.workspace.hasUnsavedWork(inTab: tab.id))
    aggregation.addStage("$limit")
    #expect(setup.workspace.hasUnsavedWork(inTab: tab.id))
    let pipeline: [BSONDocument] = [["$match": ["status": "paid"]]]
    await expectUnavailable {
        _ = try await setup.controller.showQuery(
            setup.id, namespace: orders, query: .pipeline(pipeline), execute: false, activate: false)
    }
    await expectUnavailable {
        _ = try await setup.controller.showExplain(
            setup.id, namespace: orders, query: .pipeline(pipeline), activate: false)
    }
    await expectUnavailable {
        _ = try await setup.controller.openPipelineInBuilder(
            setup.id, namespace: orders, pipeline: pipeline, activate: false)
    }
    #expect(aggregation.draft.stages.map(\.operator) == ["$limit"])

    // Run, it's remembered; the agent's pipeline is the agent's to replace again.
    aggregation.setBody("5", for: try #require(aggregation.draft.stages.first?.id))
    await aggregation.runFull()
    #expect(!setup.workspace.hasUnsavedWork(inTab: tab.id))
    _ = try await setup.controller.openPipelineInBuilder(
        setup.id, namespace: orders, pipeline: pipeline, activate: false)
    #expect(aggregation.draft.stages.map(\.operator) == ["$match"] && !setup.workspace.hasUnsavedWork(inTab: tab.id))
    _ = try await setup.controller.openPipelineInBuilder(
        setup.id, namespace: orders, pipeline: [["$limit": 1]], activate: false)
    // Reformatting it as text changes no stage; editing one makes it the user's.
    #expect(aggregation.setRawMode(true))
    aggregation.rawText += "\n"
    #expect(!setup.workspace.hasUnsavedWork(inTab: tab.id))
    aggregation.rawText = "[{ $limit: 2 }]"
    #expect(setup.workspace.hasUnsavedWork(inTab: tab.id))
    // Half-typed text that doesn't parse yet is the user's too.
    aggregation.rawText = "[{ $limit: "
    #expect(setup.workspace.hasUnsavedWork(inTab: tab.id))
    await expectUnavailable {
        _ = try await setup.controller.openPipelineInBuilder(
            setup.id, namespace: orders, pipeline: pipeline, activate: false)
    }
}

@Test("an agent doesn't stop a pipeline the user is running", .spec("MCP-37"), .timeLimit(.minutes(3)))
func runningPipelineIsTheUsers() async throws {
    let setup = Setup()
    let tab = try await setup.open("orders", view: .aggregation)
    let aggregation = try #require(setup.workspace.aggregation(for: tab))
    // Only the run reads from the connector: no previews.
    aggregation.isAutoPreviewEnabled = false
    _ = aggregation.open(pipelineText: "[{ $match: { status: 'paid' } }]")
    setup.workspace.rememberPipeline(aggregation.draft.rawText, for: tab.id)
    setup.connector.holdNextAggregate()
    let running = Task { await aggregation.runFull() }
    try await waitWhile { !setup.connector.isHoldingAggregate }
    await expectUnavailable {
        _ = try await setup.controller.showQuery(
            setup.id, namespace: orders, query: .pipeline([["$limit": 1]]), execute: true, activate: false)
    }
    setup.connector.releaseAggregate()
    await running.value
    #expect(aggregation.results.value != nil && !aggregation.wasCancelled)
}

@Test("a write waiting for the user's confirmation keeps its section's text from agents", .spec("MCP-37", "UI-03"))
func pendingWritesKeepTheirText() async throws {
    let setup = Setup()
    let tab = try await setup.open("orders")
    let documents = try #require(setup.workspace.documents(for: tab))
    await documents.gate.request(.delete(orders, filter: ["status": "x"], multi: true)) {}
    #expect(documents.gate.pending != nil)
    await expectUnavailable {
        _ = try await setup.controller.showQuery(
            setup.id, namespace: orders, query: .find(FindQuery(filter: ["a": 1])), execute: false, activate: false)
    }
    let aggregation = try #require(setup.workspace.aggregation(for: tab))
    await aggregation.gate.request(.aggregate(orders, pipeline: [["$out": "copy"]], writeStagesAllowed: true)) {}
    await expectUnavailable {
        _ = try await setup.controller.openPipelineInBuilder(
            setup.id, namespace: orders, pipeline: [["$limit": 1]], activate: false)
    }
    #expect(documents.draft.filter.isEmpty && aggregation.draft.stages.isEmpty)
}

@Test("a tab's unrun query text and pipeline make closing it ask", .spec("UI-03", "MCP-37"))
func unrunTextIsUnsavedWork() async throws {
    let setup = Setup()
    let tab = try await setup.open("orders")
    let documents = try #require(setup.workspace.documents(for: tab))
    documents.draft.sort = "{ _id: -1 }"
    #expect(await setup.controller.openTabs().first { $0.id == tab.id.uuidString }?.hasUnsavedChanges == true)
    await expectUnavailable { try await setup.controller.closeTab(tab.id.uuidString, discardingUnsavedChanges: false) }
    // Restored text (what last ran) is not the user's unsaved work.
    let restored = WorkspaceTab(kind: tab.kind, queryText: ["filter": "{ a: 1 }"], pipelineText: "[{ $limit: 1 }]")
    let workspace = WorkspaceModel(
        connections: [setup.profile], connector: setup.connector,
        stateStore: InMemoryWorkspaceStateStore(WorkspaceState(tabs: [restored], activeTabID: restored.id)))
    await workspace.connect(setup.profile.id)
    _ = workspace.documents(for: restored)
    _ = workspace.aggregation(for: restored)
    #expect(!workspace.hasUnsavedWork(inTab: restored.id))
}
