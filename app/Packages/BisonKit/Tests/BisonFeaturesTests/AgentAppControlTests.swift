import BSONCore
import BisonDomain
import BisonMCP
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

@testable import BisonFeatures

private let orders = MongoNamespace(database: "qa_shop", collection: "orders")

// MARK: - close_tab never discards unsaved work without approval (H7)

@Test(
    "a tab with unsaved work closes only with the user's approval; otherwise it's refused and kept",
    .spec("UI-03", "MCP-37"))
func closeTabKeepsUnsavedWork() async throws {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h", agentLevel: .read)
    let workspace = WorkspaceModel(connections: [profile], connector: ScriptedDatabaseConnector())
    let controller = WorkspaceAppController(driver: WorkspaceAppDriver(workspace: workspace))
    let opened = try await controller.openCollection(
        profile.id.uuidString, namespace: orders, view: .documents, activate: false)
    let tab = try #require(workspace.activeTab)
    let documents = try #require(workspace.documents(for: tab))
    #expect(await controller.openTabs().first?.hasUnsavedChanges == false)

    // A delete waiting for the user's confirmation is work closing would lose.
    await documents.gate.request(.delete(orders, filter: ["status": "x"], multi: true)) {}
    #expect(documents.gate.pending != nil)
    #expect(await controller.openTabs().first?.hasUnsavedChanges == true)
    let refused = await #expect(throws: AppControlError.self) {
        try await controller.closeTab(opened.tabID, discardingUnsavedChanges: false)
    }
    guard case .unavailable(let message)? = refused else {
        Issue.record("expected unavailable, got \(String(describing: refused))")
        return
    }
    #expect(message.contains("won't close it"))
    #expect(workspace.tabs.count == 1 && documents.gate.pending != nil)

    // Approved: it goes.
    try await controller.closeTab(opened.tabID, discardingUnsavedChanges: true)
    #expect(workspace.tabs.isEmpty)
}

@Test("an open Create Index form, or an aggregation write waiting to be confirmed, is unsaved work too", .spec("UI-03"))
func unsavedWorkInOtherSections() async throws {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h", agentLevel: .read)
    let workspace = WorkspaceModel(connections: [profile], connector: ScriptedDatabaseConnector())
    let controller = WorkspaceAppController(driver: WorkspaceAppDriver(workspace: workspace))
    _ = try await controller.openCollection(profile.id.uuidString, namespace: orders, view: .indexes, activate: false)
    let tab = try #require(workspace.activeTab)
    let indexes = try #require(workspace.indexes(for: tab))
    #expect(!workspace.hasUnsavedWork(inTab: tab.id))
    indexes.beginCreate()
    #expect(workspace.hasUnsavedWork(inTab: tab.id))
    indexes.cancelCreate()
    #expect(!workspace.hasUnsavedWork(inTab: tab.id))

    let aggregation = try #require(workspace.aggregation(for: tab))
    await aggregation.gate.request(.aggregate(orders, pipeline: [["$out": "copy"]], writeStagesAllowed: true)) {}
    #expect(aggregation.gate.pending != nil && workspace.hasUnsavedWork(inTab: tab.id))
    #expect(!workspace.hasUnsavedWork(inTab: UUID()))
}

// MARK: - open_query_in_builder leaves the user's work alone (H7, LC13)

private func builderSetup(
    connector: any DatabaseConnector = InMemoryDatabaseConnector(),
    activate: @escaping @MainActor () async -> Bool = { false }
) -> (WorkspaceAppController, QueryBuilderModel, UUID) {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h", agentLevel: .read)
    let workspace = WorkspaceModel(connections: [profile], connector: connector)
    // Its own count of scripts left looping: the real one is shared by every test running at the same time.
    let builder = QueryBuilderModel(workspace: workspace, store: InMemorySavedQueries(), abandonedRuns: { 0 })
    let controller = WorkspaceAppController(
        driver: WorkspaceAppDriver(workspace: workspace, queryBuilder: builder, activate: activate))
    return (controller, builder, profile.id)
}

private func expectUnavailable(_ error: AppControlError?, sourceLocation: SourceLocation = #_sourceLocation) {
    guard case .unavailable? = error else {
        Issue.record("expected unavailable, got \(String(describing: error))", sourceLocation: sourceLocation)
        return
    }
}

@Test("an agent can't replace Query Builder text the user hasn't saved", .spec("QRY-09"))
func agentsDontReplaceUnsavedText() async throws {
    let (controller, builder, id) = builderSetup()
    builder.text = "db.orders.find({ mine: 1 })"
    let refused = await #expect(throws: AppControlError.self) {
        _ = try await controller.openQueryBuilder(
            id.uuidString, database: "qa_shop", collection: "orders", text: "db.orders.find()", savedQueryID: nil,
            run: false, activate: false)
    }
    expectUnavailable(refused)
    #expect(builder.text == "db.orders.find({ mine: 1 })")

    // Once it's cleared, the agent's text goes in, and the agent may replace its own text later.
    builder.newQuery()
    _ = try await controller.openQueryBuilder(
        id.uuidString, database: "qa_shop", collection: "orders", text: "db.orders.find()", savedQueryID: nil,
        run: false, activate: false)
    _ = try await controller.openQueryBuilder(
        id.uuidString, database: "qa_shop", collection: "orders", text: "db.orders.countDocuments({})",
        savedQueryID: nil, run: true, activate: false)
    #expect(builder.text == "db.orders.countDocuments({})")
}

@Test(
    "an agent never stops the user's script or declines the write it waits on", .spec("QRY-10"),
    .timeLimit(.minutes(3)))
func agentsDontStopTheUsersRun() async throws {
    let (controller, builder, id) = builderSetup()
    builder.target = QueryBuilderModel.Target(connectionID: id, database: "qa_shop")
    builder.text = "db.orders.insertOne({ a: 1 });\nprint('inserted')"
    builder.run()
    try await waitWhile { builder.scriptGate?.pending == nil }
    let refused = await #expect(throws: AppControlError.self) {
        _ = try await controller.openQueryBuilder(
            id.uuidString, database: "qa_shop", collection: nil, text: "db.orders.countDocuments({})",
            savedQueryID: nil, run: true, activate: false)
    }
    expectUnavailable(refused)
    #expect(builder.scriptGate?.pending != nil && builder.isRunning)
    // The user confirms: their script finishes as they wrote it.
    await builder.scriptGate?.confirm()
    try await waitWhile { builder.isRunning }
    #expect(builder.console.contains { $0.kind == .output && $0.text == "inserted" })
}

@Test(
    "a run the user starts while Tallhorn comes forward stays theirs; the agent's run is refused", .spec("QRY-10"),
    .timeLimit(.minutes(3)))
func agentsDontTakeOverARunStartedMeanwhile() async throws {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h", agentLevel: .read)
    let workspace = WorkspaceModel(connections: [profile], connector: InMemoryDatabaseConnector())
    let builder = QueryBuilderModel(workspace: workspace, store: InMemorySavedQueries(), abandonedRuns: { 0 })
    let id = profile.id
    let controller = WorkspaceAppController(
        driver: WorkspaceAppDriver(workspace: workspace, queryBuilder: builder) {
            // While Bison is being activated, the user writes and runs a script of their own.
            builder.text = "db.orders.insertOne({ b: 1 })"
            builder.run()
            while builder.scriptGate?.pending == nil { await Task.yield() }
            return true
        })
    let refused = await #expect(throws: AppControlError.self) {
        _ = try await controller.openQueryBuilder(
            id.uuidString, database: "qa_shop", collection: nil, text: "db.orders.countDocuments({})",
            savedQueryID: nil, run: true, activate: true)
    }
    expectUnavailable(refused)
    #expect(builder.scriptGate?.pending != nil && builder.text == "db.orders.insertOne({ b: 1 })")
    builder.scriptGate?.cancel()
    try await waitWhile { builder.isRunning }
}

@Test("the Query Builder's refusals and failures reach agents in English", .spec("QRY-09"))
func builderFailuresAreEnglish() async throws {
    let (controller, _, id) = builderSetup()
    let noCollection = await #expect(throws: AppControlError.self) {
        _ = try await controller.openQueryBuilder(
            id.uuidString, database: "qa_shop", collection: nil, text: "{ status: 'paid' }", savedQueryID: nil,
            run: true, activate: false)
    }
    #expect(noCollection == .failed("Name the collection: pass `collection`, or write db.<collection>.find(…)."))

    let down = ConnectionProfile(name: "Down", uri: "mongodb://down.invalid:27017", agentLevel: .read)
    let workspace = WorkspaceModel(
        connections: [down], connector: InMemoryDatabaseConnector(failingHosts: ["down.invalid:27017"]))
    let driver = WorkspaceAppDriver(
        workspace: workspace, queryBuilder: QueryBuilderModel(workspace: workspace, store: InMemorySavedQueries()))
    let failing = WorkspaceAppController(driver: driver)
    func failure() async -> AppControlError? {
        await #expect(throws: AppControlError.self) {
            _ = try await failing.openQueryBuilder(
                down.id.uuidString, database: "qa_shop", collection: "orders", text: "db.orders.find()",
                savedQueryID: nil, run: true, activate: false)
        }
    }
    // In another language the agent gets English; the user reads Bison's own message in the Query Builder.
    driver.englishUI = false
    #expect(await failure() == .failed("The query failed in Tallhorn; the user can see why in the Query Builder."))
    // In English, Bison's own title is already English and says more.
    driver.englishUI = true
    let failed = await failure()
    guard case .failed(let problem)? = workspace.node(down.id)?.state else {
        Issue.record("expected the connection to have failed")
        return
    }
    #expect(failed == .failed(problem.title))
}

@Test("show_query and open_collection failures reach agents in English", .spec("MCP-21"))
func tabFailuresAreEnglish() async throws {
    let down = ConnectionProfile(name: "Down", uri: "mongodb://down.invalid:27017", agentLevel: .read)
    let workspace = WorkspaceModel(
        connections: [down], connector: InMemoryDatabaseConnector(failingHosts: ["down.invalid:27017"]))
    let driver = WorkspaceAppDriver(workspace: workspace)
    let controller = WorkspaceAppController(driver: driver)
    driver.englishUI = false
    let open = await #expect(throws: AppControlError.self) {
        _ = try await controller.openCollection(
            down.id.uuidString, namespace: orders, view: .documents, activate: false)
    }
    #expect(open == .failed("Tallhorn couldn't connect. The user can see why in Tallhorn."))

    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h", agentLevel: .read)
    let connector = ScriptedDatabaseConnector()
    let live = WorkspaceModel(connections: [profile], connector: connector)
    let liveDriver = WorkspaceAppDriver(workspace: live)
    let shown = WorkspaceAppController(driver: liveDriver)
    // A problem as Bison shows it to a user whose Bison runs in German.
    let german = Problem(title: "Abfrage fehlgeschlagen", message: "Der Server hat die Abfrage abgelehnt.")
    connector.failFind(with: german)
    connector.failAggregate(with: german)
    func failure(_ query: AppQuery) async -> AppControlError? {
        await #expect(throws: AppControlError.self) {
            _ = try await shown.showQuery(
                profile.id.uuidString, namespace: orders, query: query, execute: true, activate: false)
        }
    }
    liveDriver.englishUI = false
    let english = AppControlError.failed("The query failed in Tallhorn. The user can see why in the tab.")
    #expect(await failure(.find(FindQuery(filter: ["a": 1]))) == english)
    #expect(await failure(.pipeline([["$match": ["a": 1]]])) == english)
    let lookup = await #expect(throws: AppControlError.self) {
        _ = try await shown.showDocument(profile.id.uuidString, namespace: orders, id: .int32(1), activate: false)
    }
    #expect(lookup == english)
    // When Bison runs in English, its titles are English already.
    liveDriver.englishUI = true
    #expect(await failure(.find(FindQuery(filter: ["a": 1]))) == .failed(german.title))
}

@Test("agent-facing text is Tallhorn's own only when Tallhorn runs in English")
func agentFacingTextFollowsTheLanguage() {
    #expect(AgentFacingText.choose("Nicht erlaubt", otherwise: "Not allowed.", englishUI: false) == "Not allowed.")
    #expect(AgentFacingText.choose("Not allowed", otherwise: "Not allowed.", englishUI: true) == "Not allowed")
}
