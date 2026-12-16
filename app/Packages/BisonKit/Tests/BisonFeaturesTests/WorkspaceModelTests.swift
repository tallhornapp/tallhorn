import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteKeychain
import SuiteStorage
import SuiteTestSupport
import Testing

private struct Boom: Error {}

private func makeModel(
    _ connector: ScriptedDatabaseConnector = ScriptedDatabaseConnector(),
    profiles: [ConnectionProfile] = [ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017")]
) -> (WorkspaceModel, ScriptedDatabaseConnector, UUID) {
    let model = WorkspaceModel(connections: profiles, connector: connector)
    return (model, connector, profiles.first?.id ?? UUID())
}

@Test("a fresh workspace has no connections", .spec("UI-05"))
func emptyWorkspace() {
    let model = WorkspaceModel(connector: ScriptedDatabaseConnector())
    #expect(model.hasNoConnections)
    #expect(model.visibleConnections.isEmpty)
}

@Test("expanding a connection connects once and lists its databases", .spec("UI-02"))
func expandConnects() async {
    let (model, connector, id) = makeModel()
    await model.setExpanded(true, connection: id)
    #expect(model.node(id)?.state == .connected)
    #expect(model.node(id)?.databases.map(\.info.name) == ["qa_empty", "qa_shop", "qa_types"])
    #expect(model.expandedConnections.contains(id))
    await model.setExpanded(true, connection: id)  // already connected: no reconnect
    #expect(connector.calls.connect == 1)
    await model.setExpanded(false, connection: id)
    #expect(!model.expandedConnections.contains(id))
    #expect(model.node(id)?.state == .connected)  // collapsing doesn't disconnect
}

@Test("the connecting state is visible while the connection is in flight, and a second connect joins it")
func connectingState() async throws {
    let (model, connector, id) = makeModel()
    connector.holdNextConnect()
    let task = Task { await model.connect(id) }
    try await waitWhile { !connector.isHoldingConnect }
    #expect(model.node(id)?.state == .connecting)
    let second = Task { await model.connect(id) }  // waits for the same attempt instead of starting another
    for _ in 0..<50 { await Task.yield() }
    connector.releaseConnect()
    await task.value
    await second.value
    #expect(model.node(id)?.state == .connected)
    #expect(connector.calls.connect == 1)
}

@Test("connection failures become a failed state with a Problem, and retry recovers", .spec("UI-02"))
func connectionFailure() async {
    let (model, connector, id) = makeModel()
    connector.failConnect(with: Problem(title: "Can't reach localhost", message: "refused"))
    await model.connect(id)
    guard case .failed(let problem)? = model.node(id)?.state else {
        Issue.record("expected failure")
        return
    }
    #expect(problem.title == "Can't reach localhost")
    connector.failConnect(with: nil)
    await model.connect(id)
    #expect(model.node(id)?.state == .connected)
}

@Test("a failure listing databases also fails the connection with a wrapped Problem")
func listDatabasesFailure() async {
    let (model, connector, id) = makeModel()
    connector.failListDatabases(with: Boom())
    await model.connect(id)
    guard case .failed(let problem)? = model.node(id)?.state else {
        Issue.record("expected failure")
        return
    }
    #expect(problem.details?.contains("Boom") == true)
    #expect(connector.calls.close == 1)  // the half-open client isn't leaked
}

@Test("expanding a database lists its collections once and caches them", .spec("UI-02"))
func expandDatabase() async {
    let (model, connector, id) = makeModel()
    await model.connect(id)
    await model.setExpanded(true, database: "qa_shop", connection: id)
    let collections = model.node(id)?.databases.first { $0.info.name == "qa_shop" }?.collections.value
    #expect(collections?.map(\.name) == ["users", "orders", "paid_orders", "metrics"])
    await model.setExpanded(false, database: "qa_shop", connection: id)
    await model.setExpanded(true, database: "qa_shop", connection: id)
    #expect(connector.calls.listCollections == ["qa_shop"])
    #expect(model.expandedDatabases.contains(.init(id, "qa_shop")))
}

@Test("a failed collection listing can be retried")
func collectionsFailure() async {
    let (model, connector, id) = makeModel()
    await model.connect(id)
    connector.failListCollections(with: Problem(title: "Not authorized", message: "listCollections"))
    await model.loadCollections(database: "qa_types", connection: id)
    #expect(
        model.node(id)?.databases.first { $0.info.name == "qa_types" }?.collections.problem?.title == "Not authorized")
    connector.failListCollections(with: nil)
    await model.loadCollections(database: "qa_types", connection: id)
    #expect(model.node(id)?.databases.first { $0.info.name == "qa_types" }?.collections.value?.count == 1)
}

/// The sidebar's "Loading…" row starts the listing, and the listing's first state change replaces the row, which
/// cancels the row's task (TestFlight: every open database read "Something went wrong" until Retry).
@Test(
    "a collection listing isn't failed by the caller that started it going away", .spec("UI-02"),
    .timeLimit(.minutes(3)))
func collectionListingOutlivesItsCaller() async throws {
    let (model, connector, id) = makeModel()
    await model.connect(id)
    connector.holdNextListCollections()
    let row = Task { await model.loadCollections(database: "qa_shop", connection: id) }
    try await waitWhile { !connector.isHoldingListCollections }
    row.cancel()
    connector.releaseListCollections()
    await row.value
    let collections = model.node(id)?.databases.first { $0.info.name == "qa_shop" }?.collections
    #expect(collections?.problem == nil)
    #expect(collections?.value?.map(\.name) == ["users", "orders", "paid_orders", "metrics"])
}

@Test(
    "everyone asking for a database's collections waits for the one listing under way", .spec("UI-02"),
    .timeLimit(.minutes(3)))
func collectionListingIsShared() async throws {
    let (model, connector, id) = makeModel()
    await model.connect(id)
    connector.holdNextListCollections()
    let first = Task { await model.loadCollections(database: "qa_shop", connection: id) }
    try await waitWhile { !connector.isHoldingListCollections }
    // Nothing suspends between `started` and joining the listing, so once it's set the second caller is waiting.
    let started = Flag()
    let second = Task {
        started.isSet = true
        await model.loadCollections(database: "qa_shop", connection: id)
        return model.node(id)?.databases.first { $0.info.name == "qa_shop" }?.collections.value?.map(\.name)
    }
    try await waitWhile { !started.isSet }
    connector.releaseListCollections()
    await first.value
    #expect(await second.value == ["users", "orders", "paid_orders", "metrics"])
    #expect(connector.calls.listCollections == ["qa_shop"])
}

@Test(
    "disconnecting stops a collection listing under way, and connecting again lists afresh", .spec("UI-02"),
    .timeLimit(.minutes(3)))
func collectionListingEndsWithItsSession() async throws {
    let (model, connector, id) = makeModel()
    await model.connect(id)
    connector.holdNextListCollections()
    let stale = Task { await model.loadCollections(database: "qa_shop", connection: id) }
    try await waitWhile { !connector.isHoldingListCollections }
    await model.disconnect(id)
    #expect(!connector.isHoldingListCollections, "the listing was stopped, so closing doesn't wait for it")
    connector.releaseListCollections()  // only if it wasn't stopped, so the test ends either way
    await stale.value

    await model.connect(id)
    await model.loadCollections(database: "qa_shop", connection: id)
    #expect(connector.calls.listCollections == ["qa_shop", "qa_shop"])
    #expect(
        model.node(id)?.databases.first { $0.info.name == "qa_shop" }?.collections.value?.map(\.name) == [
            "users", "orders", "paid_orders", "metrics",
        ])
}

@Test("loading collections before connecting, or for unknown databases, does nothing")
func loadCollectionsGuards() async {
    let (model, connector, id) = makeModel()
    await model.loadCollections(database: "qa_shop", connection: id)
    await model.connect(id)
    await model.loadCollections(database: "nope", connection: id)
    #expect(connector.calls.listCollections.isEmpty)
    await model.connect(UUID())  // unknown connection is ignored
}

@Test("disconnect closes the client, clears children and moves selection up to the connection")
func disconnect() async {
    let (model, connector, id) = makeModel()
    await model.setExpanded(true, connection: id)
    await model.setExpanded(true, database: "qa_shop", connection: id)
    model.selection = .collection(id, database: "qa_shop", name: "users")
    await model.disconnect(id)
    #expect(model.node(id)?.state == .disconnected)
    #expect(model.node(id)?.databases.isEmpty == true)
    #expect(model.expandedConnections.isEmpty && model.expandedDatabases.isEmpty)
    #expect(model.selection == .connection(id))
    #expect(connector.calls.close == 1)
    await model.disconnect(UUID())  // unknown id is ignored
}

@Test("refresh reloads databases and forgets collections; refresh of a disconnected connection connects")
func refresh() async {
    let (model, connector, id) = makeModel()
    await model.refresh(id)
    #expect(model.node(id)?.state == .connected)
    await model.setExpanded(true, database: "qa_shop", connection: id)
    connector.setCatalog(["only": []])
    await model.refresh(id)
    #expect(model.node(id)?.databases.map(\.info.name) == ["only"])
    #expect(model.expandedDatabases.isEmpty)
    connector.failListDatabases(with: Boom())
    await model.refresh(id)
    if case .failed? = model.node(id)?.state {} else { Issue.record("expected failure after refresh error") }
    #expect(connector.calls.close == 1)  // the broken client is closed, and reconnecting opens a fresh one
    connector.failListDatabases(with: nil)
    await model.connect(id)
    #expect(model.node(id)?.state == .connected)
    #expect(connector.calls.close == 1)
}

@Test("filter matches connections by name or host, and loaded databases/collections by name", .spec("UI-02"))
func filtering() async {
    let prod = ConnectionProfile(name: "Production", uri: "mongodb+srv://cluster0.mongodb.net")
    let local = ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017")
    let (model, _, _) = makeModel(profiles: [local, prod])
    await model.connect(local.id)
    await model.loadCollections(database: "qa_shop", connection: local.id)

    model.filterText = "mongodb.net"
    #expect(model.visibleConnections.map(\.profile.name) == ["Production"])

    model.filterText = "ORDERS"
    let visible = model.visibleConnections
    #expect(visible.map(\.profile.name) == ["Local"])
    #expect(visible.first?.databases.map(\.info.name) == ["qa_shop"])
    #expect(visible.first?.databases.first?.collections.value?.map(\.name) == ["orders", "paid_orders"])

    model.filterText = "qa_types"
    #expect(model.visibleConnections.first?.databases.map(\.info.name) == ["qa_types"])

    model.filterText = "zzz"
    #expect(model.visibleConnections.isEmpty)
    model.filterText = " "
    #expect(model.visibleConnections.count == 2)
}

@Test("new connection: begin, cancel, and commit a valid editor selects it", .spec("CONN-01"))
func newConnectionFlow() async {
    let model = WorkspaceModel(connector: ScriptedDatabaseConnector())
    model.beginNewConnection()
    #expect(model.editor?.mode == .new)
    model.cancelEditor()
    #expect(model.editor == nil)
    #expect(!(await model.commitEditor()))

    model.beginNewConnection()
    model.editor?.uriText = "nope"
    #expect(!(await model.commitEditor()))
    model.editor?.uriText = "mongodb://db.example.com:27017"
    model.editor?.environment = .staging
    #expect(await model.commitEditor())
    #expect(model.editor == nil)
    let added = model.connections.last?.profile
    #expect(added?.name == "db.example.com:27017")
    #expect(added?.environment == .staging)
    #expect(model.selection == added.map { .connection($0.id) })
}

@Test("selection exposes its connection id")
func selectionConnectionID() {
    let id = UUID()
    #expect(SidebarSelection.connection(id).connectionID == id)
    #expect(SidebarSelection.database(id, "db").connectionID == id)
    #expect(SidebarSelection.collection(id, database: "db", name: "c").connectionID == id)
}

@Test("the app environment seeds the test cluster and sample catalog in demo modes")
func environmentSeeding() {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bison-seed-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let plain = AppEnvironment.live(configuration: .init(mode: .uiTest, dataDirectory: dir))
    #expect(plain.workspace.hasNoConnections)

    let sample = AppEnvironment.live(configuration: .init(mode: .uiTest, dataDirectory: dir, usesSampleCatalog: true))
    #expect(sample.workspace.connections.map(\.profile.name) == ["Sample", "Unreachable"])

    let seeded = AppEnvironment.live(
        configuration: .init(mode: .uiTest, dataDirectory: dir, testMongoDBURI: "mongodb://h:1"))
    #expect(seeded.workspace.connections.first?.profile.environment == .development)
    #expect(seeded.configuration.testMongoDBURI == "mongodb://h:1")
}

// MARK: - Persistence and deletion

@Test("added connections are saved and shown without their password", .spec("CONN-06"))
func addPersists() async throws {
    let repository = try StoredConnectionRepository.inMemory()
    let model = WorkspaceModel(connector: ScriptedDatabaseConnector(), repository: repository)
    model.beginNewConnection()
    model.editor?.uriText = "mongodb://u:secret@h.example.com"
    #expect(await model.commitEditor())
    #expect(model.connections.first?.profile.uri == "mongodb://u@h.example.com")
    #expect(try repository.loadAll().count == 1)
}

@Test("connecting uses the saved password from the Keychain", .spec("CONN-06"))
func connectResolvesPassword() async throws {
    let repository = try StoredConnectionRepository.inMemory()
    let connector = ScriptedDatabaseConnector()
    let model = WorkspaceModel(connector: connector, repository: repository)
    model.add(ConnectionProfile(name: "x", uri: "mongodb://u:secret@h"))
    let id = try #require(model.connections.first?.id)
    await model.connect(id)
    #expect(connector.calls.connectedURIs == ["mongodb://u:secret@h"])
}

@Test("a failing store reports a problem instead of silently losing the connection")
func saveFailure() async throws {
    let model = WorkspaceModel(connector: ScriptedDatabaseConnector(), repository: FailingConnectionRepository())
    model.beginNewConnection()
    #expect(!(await model.commitEditor()))
    #expect(model.problem?.title.contains("Couldn't save") == true)
    #expect(model.editor != nil)  // the sheet stays open with the user's input
    #expect(model.connections.isEmpty)

    // Credentials can't be resolved either → the connection fails with a Problem.
    let other = WorkspaceModel(
        connections: [ConnectionProfile(name: "x", uri: "mongodb://h")], connector: ScriptedDatabaseConnector(),
        repository: FailingConnectionRepository())
    let id = try #require(other.connections.first?.id)
    await other.connect(id)
    if case .failed? = other.node(id)?.state {} else { Issue.record("expected failure") }
}

@Test("delete asks first, then disconnects, forgets the connection and clears selection", .spec("CONN-06"))
func deleteFlow() async throws {
    let repository = try StoredConnectionRepository.inMemory()
    let connector = ScriptedDatabaseConnector()
    let model = WorkspaceModel(connector: connector, repository: repository)
    model.add(ConnectionProfile(name: "gone", uri: "mongodb://h"))
    let id = try #require(model.connections.first?.id)
    await model.connect(id)
    model.selection = .database(id, "qa_shop")

    model.requestDelete(id)
    #expect(model.pendingDeletion == id)
    model.cancelDelete()
    #expect(model.pendingDeletion == nil)
    await model.confirmDelete(UUID())  // unknown id: no-op
    #expect(model.connections.count == 1)

    // The dialog dismisses (clearing pendingDeletion) before the button's task runs — must still delete.
    model.requestDelete(id)
    model.cancelDelete()
    await model.confirmDelete(id)
    #expect(model.connections.isEmpty)
    #expect(model.selection == nil)
    #expect(connector.calls.close == 1)
    #expect(try repository.loadAll().isEmpty)
}

@Test("a failed delete keeps the connection and reports why")
func deleteFailure() async throws {
    let model = WorkspaceModel(
        connections: [ConnectionProfile(name: "stays", uri: "mongodb://h")], connector: ScriptedDatabaseConnector(),
        repository: FailingConnectionRepository())
    let id = try #require(model.connections.first?.id)
    model.requestDelete(id)
    await model.confirmDelete(id)
    #expect(model.pendingDeletion == nil)
    #expect(model.connections.count == 1)
    #expect(model.problem?.title.contains("Couldn't delete") == true)
}

@Test("menu commands act on the selected connection and are enabled only when they apply", .spec("UI-02"))
func connectionMenuCommands() async {
    let (model, connector, id) = makeModel()
    #expect(model.selectedConnection == nil && !model.canConnectSelection && !model.isSelectionConnected)
    await model.connectSelection()  // nothing selected: nothing happens
    await model.disconnectSelection()
    await model.refreshSelection()
    model.editSelection()
    model.duplicateSelection()
    model.deleteSelection()
    #expect(connector.calls.connect == 0 && model.editor == nil && model.pendingDeletion == nil)

    model.selection = .database(id, "qa_shop")
    #expect(model.selectedConnection?.id == id)
    #expect(model.canConnectSelection && !model.isSelectionConnected)
    await model.connectSelection()
    #expect(model.node(id)?.state == .connected && model.expandedConnections.contains(id))
    #expect(!model.canConnectSelection && model.isSelectionConnected)

    await model.refreshSelection()
    #expect(connector.calls.listDatabases == 2)
    await model.disconnectSelection()
    #expect(model.node(id)?.state == .disconnected && model.canConnectSelection)

    model.editSelection()
    #expect(model.editor?.name == "Local")
    model.cancelEditor()
    model.duplicateSelection()
    #expect(model.editor?.name == "Local Copy")
    model.cancelEditor()
    model.deleteSelection()
    #expect(model.pendingDeletion == id)
}

@Test("making an open connection read-only or production reopens it, so open tabs get the new guard", .spec("CONN-17"))
func safetyFlagChangesReopen() async throws {
    let (model, connector, id) = makeModel()
    await model.connect(id)
    model.selection = .collection(id, database: "qa_shop", name: "orders")
    let tab = try #require(model.activeTab)
    let before = try #require(model.documents(for: tab))
    var profile = try #require(model.node(id)?.profile)
    profile.isReadOnly = true
    #expect(await model.update(profile))
    #expect(model.node(id)?.state == .disconnected)
    await model.connect(id)
    let after = try #require(model.documents(for: tab))
    #expect(after !== before)
    // The new client refuses writes whatever asks.
    let client = try #require(model.client(for: id))
    await #expect(throws: (any Error).self) {
        _ = try await client.delete(
            ["_id": 1], in: MongoNamespace(database: "qa_shop", collection: "orders"), multi: false)
    }
    #expect(connector.calls.writes.isEmpty)

    profile.environment = .production
    #expect(await model.update(profile))
    #expect(model.node(id)?.state == .disconnected)
    // A rename alone keeps the connection open.
    await model.connect(id)
    profile.name = "Renamed"
    #expect(await model.update(profile))
    #expect(model.node(id)?.state == .connected)
}

@Test("a database's overview exists while connected, is kept, and is dropped on disconnect", .spec("UI-08"))
func databaseOverviewLifecycle() async throws {
    let (model, _, id) = makeModel()
    #expect(model.overview(of: "qa_shop", connection: id) == nil)
    await model.connect(id)
    let overview = try #require(model.overview(of: "qa_shop", connection: id))
    #expect(model.overview(of: "qa_shop", connection: id) === overview)
    #expect(model.overview(of: "qa_types", connection: id) !== overview)
    await overview.load()
    #expect(overview.visibleRows.map(\.id) == ["metrics", "orders", "paid_orders", "users"])

    await model.disconnect(id)
    await model.connect(id)
    #expect(model.overview(of: "qa_shop", connection: id) !== overview)
}

@Test("opening a collection from the overview selects it and reveals it in the sidebar", .spec("UI-08"))
func showCollectionFromOverview() async {
    let (model, _, id) = makeModel()
    await model.connect(id)
    await model.showCollection("orders", database: "qa_shop", connection: id)
    #expect(model.selection?.collectionKind == .collection(connection: id, database: "qa_shop", collection: "orders"))
    #expect(model.expandedDatabases.contains(WorkspaceModel.DatabaseKey(id, "qa_shop")))
    #expect(model.node(id)?.databases.first { $0.info.name == "qa_shop" }?.collections.value?.count == 4)

    await model.showCollection("users", database: "qa_shop", connection: id, section: .indexes)
    #expect(model.selection == .section(id, database: "qa_shop", collection: "users", .indexes))
    #expect(model.activeTab?.section == .indexes)
}

@Test("a connection's overview exists while connected and opens databases in the sidebar", .spec("UI-09"))
func connectionOverviewLifecycle() async throws {
    let (model, _, id) = makeModel()
    #expect(model.overview(of: id) == nil)
    await model.connect(id)
    let overview = try #require(model.overview(of: id))
    #expect(model.overview(of: id) === overview)
    await overview.load()
    #expect(overview.visibleRows.map(\.id) == ["qa_empty", "qa_shop", "qa_types"])

    await model.showDatabase("qa_shop", connection: id)
    #expect(model.selection == .database(id, "qa_shop"))
    #expect(model.expandedDatabases.contains(WorkspaceModel.DatabaseKey(id, "qa_shop")))

    await model.disconnect(id)
    await model.connect(id)
    #expect(model.overview(of: id) !== overview)
}

// MARK: - Refresh, disconnect and edits racing a connection

@Test("a refresh that fails after another connection was deleted marks its own row", .spec("UI-02"))
func refreshFailureAfterDeletion() async throws {
    let a = ConnectionProfile(name: "A", uri: "mongodb://a:1")
    let b = ConnectionProfile(name: "B", uri: "mongodb://b:1")
    let c = ConnectionProfile(name: "C", uri: "mongodb://c:1")
    let (model, connector, _) = makeModel(profiles: [a, b, c])
    for id in [a.id, b.id, c.id] { await model.connect(id) }
    connector.holdNextListDatabases()
    let refreshing = Task { await model.refresh(b.id) }
    try await waitWhile { !connector.isHoldingListDatabases }
    await model.confirmDelete(a.id)  // B moves up a row while its refresh waits
    connector.failListDatabases(with: Boom())
    connector.releaseListDatabases()
    await refreshing.value
    if case .failed? = model.node(b.id)?.state {} else { Issue.record("B's own row should show the failure") }
    #expect(model.client(for: b.id) == nil)
    #expect(model.node(c.id)?.state == .connected && model.client(for: c.id) != nil)
}

@Test(
    "a refresh that fails closes the connection as Disconnect does: its rows go, and whatever ran on it hears",
    .spec("UI-02"))
func refreshFailureTellsObservers() async throws {
    // QA review Rm5: the client closed, but its databases stayed listed and runs on it weren't told.
    let profile = ConnectionProfile(name: "A", uri: "mongodb://a:1")
    let (model, connector, _) = makeModel(profiles: [profile])
    var closed: [UUID] = []
    model.observeDisconnects { closed.append($0) }
    await model.connect(profile.id)
    #expect(!(model.node(profile.id)?.databases.isEmpty ?? true))
    connector.failListDatabases(with: Boom())
    await model.refresh(profile.id)
    #expect(closed == [profile.id])
    #expect(model.node(profile.id)?.databases.isEmpty == true)
}

@Test("a refresh that fails after a reconnect leaves the new connection alone", .spec("UI-02"))
func refreshFailureAfterReconnect() async throws {
    let (model, connector, id) = makeModel()
    await model.connect(id)
    connector.holdNextListDatabases()
    let refreshing = Task { await model.refresh(id) }
    try await waitWhile { !connector.isHoldingListDatabases }
    await model.disconnect(id)
    await model.connect(id)
    #expect(connector.calls.close == 1)
    connector.failListDatabases(with: Boom())
    connector.releaseListDatabases()
    await refreshing.value
    #expect(model.node(id)?.state == .connected)
    #expect(model.client(for: id) != nil)
    #expect(connector.calls.close == 1)  // the old client isn't closed twice, the new one not at all
}

@Test("a refresh that finishes after a disconnect doesn't bring the databases back", .spec("UI-02"))
func refreshAfterDisconnect() async throws {
    let (model, connector, id) = makeModel()
    await model.connect(id)
    connector.holdNextListDatabases()
    let refreshing = Task { await model.refresh(id) }
    try await waitWhile { !connector.isHoldingListDatabases }
    await model.disconnect(id)
    connector.releaseListDatabases()
    await refreshing.value
    #expect(model.node(id)?.state == .disconnected)
    #expect(model.node(id)?.databases.isEmpty == true)
}

@Test("disconnecting during a connection attempt stops it: its client is closed, never installed", .spec("UI-02"))
func disconnectStopsAttempt() async throws {
    let (model, connector, id) = makeModel()
    connector.holdNextConnect()
    let attempt = Task { await model.connect(id) }
    try await waitWhile { !connector.isHoldingConnect }
    await model.disconnect(id)
    connector.releaseConnect()
    await attempt.value
    #expect(model.node(id)?.state == .disconnected)
    #expect(model.client(for: id) == nil && model.node(id)?.databases.isEmpty == true)
    #expect(connector.calls.close == 1)
}

@Test("editing a connection during an attempt drops the attempt; the next connect uses the new settings")
func editStopsAttempt() async throws {
    let (model, connector, id) = makeModel()
    connector.holdNextConnect()
    let attempt = Task { await model.connect(id) }
    try await waitWhile { !connector.isHoldingConnect }
    var profile = try #require(model.node(id)?.profile)
    profile.uri = "mongodb://new-host:27017"
    #expect(await model.update(profile))
    connector.releaseConnect()
    await attempt.value
    #expect(model.node(id)?.state == .disconnected && model.client(for: id) == nil)
    #expect(connector.calls.close == 1)

    await model.connect(id)
    #expect(model.node(id)?.state == .connected)
    #expect(connector.calls.connectedURIs == ["mongodb://localhost:27017", "mongodb://new-host:27017"])
}

@Test("an attempt that fails after a disconnect leaves the connection disconnected, not failed")
func staleAttemptFailureIgnored() async throws {
    let (model, connector, id) = makeModel()
    connector.holdNextConnect()
    let attempt = Task { await model.connect(id) }
    try await waitWhile { !connector.isHoldingConnect }
    await model.disconnect(id)
    connector.failConnect(with: Boom())
    connector.releaseConnect()
    await attempt.value
    #expect(model.node(id)?.state == .disconnected)
}

@Test("Refresh reloads databases and their statistics, and keeps each collection's unrun query", .spec("UI-02"))
func refreshKeepsCollectionModels() async throws {
    let (model, _, id) = makeModel()
    await model.connect(id)
    model.selection = .collection(id, database: "qa_shop", name: "orders")
    let tab = try #require(model.activeTab)
    let documents = try #require(model.documents(for: tab))
    documents.draft.filter = "{ status: 'paid' }"  // typed, not run yet
    let aggregation = try #require(model.aggregation(for: tab))
    let indexes = try #require(model.indexes(for: tab))
    let overview = try #require(model.overview(of: "qa_shop", connection: id))
    let connectionOverview = try #require(model.overview(of: id))
    await model.refresh(id)
    #expect(model.documents(for: tab) === documents)
    #expect(model.documents(for: tab)?.draft.filter == "{ status: 'paid' }")
    #expect(model.aggregation(for: tab) === aggregation && model.indexes(for: tab) === indexes)
    #expect(model.overview(of: "qa_shop", connection: id) !== overview)
    #expect(model.overview(of: id) !== connectionOverview)
}

@Test("while filtering, only databases whose collections are loaded open, so none spins forever", .spec("UI-02"))
func filteringOpensOnlyLoadedDatabases() async throws {
    let (model, _, id) = makeModel()
    await model.connect(id)
    await model.loadCollections(database: "qa_shop", connection: id)
    func open() -> [String] {
        (model.visibleConnections.first?.databases ?? []).filter { model.isExpanded($0, connection: id) }
            .map(\.info.name)
    }
    model.filterText = "qa"
    #expect(model.isFiltering)
    #expect(model.visibleConnections.first?.databases.map(\.info.name) == ["qa_empty", "qa_shop", "qa_types"])
    #expect(open() == ["qa_shop"])
    await model.setExpanded(true, database: "qa_types", connection: id)  // the user opens one: it loads
    #expect(open() == ["qa_shop", "qa_types"])
    model.filterText = "  "  // blank: no filter, so only what the user opened
    #expect(!model.isFiltering && open() == ["qa_types"])
}

// MARK: - Connection files (CONN-04)

private func fileProfile(_ path: String = "/certs/ca.pem") -> ConnectionProfile {
    ConnectionProfile(
        name: "TLS", uri: "mongodb://localhost:27017/?tls=true&tlsCAFile=\(MongoURI.encodeUserInfo(path))",
        fileBookmarks: [path: FakeConnectionFileAccess.bookmark(path)])
}

@Test("a connection's files are open from before it connects until it closes", .spec("CONN-04"))
func filesHeldWhileConnected() async throws {
    let files = FakeConnectionFileAccess()
    let connector = ScriptedDatabaseConnector()
    let profile = fileProfile()
    let model = WorkspaceModel(connections: [profile], connector: connector, fileAccess: files)
    await model.connect(profile.id)
    #expect(model.node(profile.id)?.state == .connected)
    #expect(files.calls.opened == [profile.uri] && files.calls.held == 1)
    await model.disconnect(profile.id)
    #expect(files.calls.held == 0)

    await model.connect(profile.id)
    connector.failListDatabases(with: Boom())
    await model.refresh(profile.id)  // a failed refresh closes the connection, and gives up its files
    #expect(files.calls.held == 0)
}

@Test("a file that moved is connected to at its new path, and the connection is saved with it", .spec("CONN-04"))
func movedFileRemembered() async throws {
    let files = FakeConnectionFileAccess()
    let connector = ScriptedDatabaseConnector()
    let repository = try StoredConnectionRepository.inMemory()
    try repository.save(fileProfile("/old/ca.pem"))
    let profile = try #require(try repository.loadAll().first)
    let model = WorkspaceModel(
        connections: [profile], connector: connector, repository: repository, fileAccess: files)
    files.move("/old/ca.pem", to: "/new/ca.pem")
    await model.connect(profile.id)
    #expect(connector.calls.connectedURIs == ["mongodb://localhost:27017/?tls=true&tlsCAFile=%2Fnew%2Fca.pem"])
    let saved = try #require(try repository.loadAll().first)
    #expect(saved.uri == "mongodb://localhost:27017/?tls=true&tlsCAFile=%2Fnew%2Fca.pem")
    #expect(saved.fileBookmarks == ["/new/ca.pem": FakeConnectionFileAccess.bookmark("/new/ca.pem")])
    #expect(model.node(profile.id)?.profile == saved)
}

@Test("a moved file's new path that can't be saved is still used for this connection", .spec("CONN-04"))
func movedFileSaveFailure() async throws {
    let files = FakeConnectionFileAccess()
    let database = try AppDatabase.inMemory(migrations: StoredConnectionRepository.migrations)
    let repository = StoredConnectionRepository(database: database, keychain: InMemoryKeychainClient())
    let profile = fileProfile("/old/ca.pem")
    try repository.save(profile)
    let model = WorkspaceModel(
        connections: try repository.loadAll(), connector: ScriptedDatabaseConnector(), repository: repository,
        fileAccess: files)
    try database.write { db in try db.execute(sql: "DROP TABLE connection") }  // the save will fail
    files.move("/old/ca.pem", to: "/new/ca.pem")
    await model.connect(profile.id)
    #expect(model.node(profile.id)?.state == .connected)
    #expect(model.node(profile.id)?.profile.uri.contains("%2Fnew%2Fca.pem") == true)
}

@Test("a file that can't be opened fails the connection with its problem, before anything connects", .spec("CONN-04"))
func unopenableFileFailsConnection() async {
    let files = FakeConnectionFileAccess()
    files.failOpening(with: Problem(title: "Can't find the CA file “ca.pem”", message: "It was moved or deleted."))
    let connector = ScriptedDatabaseConnector()
    let profile = fileProfile()
    let model = WorkspaceModel(connections: [profile], connector: connector, fileAccess: files)
    await model.connect(profile.id)
    guard case .failed(let problem)? = model.node(profile.id)?.state else {
        Issue.record("expected a failure")
        return
    }
    #expect(problem.title == "Can't find the CA file “ca.pem”")
    #expect(connector.calls.connect == 0 && files.calls.held == 0)
}

@Test("disconnecting while a connection's files open means it never connects", .spec("CONN-04"))
func disconnectWhileOpeningFiles() async throws {
    let files = FakeConnectionFileAccess()
    let connector = ScriptedDatabaseConnector()
    let profile = fileProfile()
    let model = WorkspaceModel(connections: [profile], connector: connector, fileAccess: files)
    files.holdNextOpen()
    let attempt = Task { await model.connect(profile.id) }
    try await waitWhile { !files.isHoldingOpen }
    await model.disconnect(profile.id)
    files.releaseOpen()
    await attempt.value
    #expect(connector.calls.connect == 0 && files.calls.held == 0)
    #expect(model.node(profile.id)?.state == .disconnected)
}

@Test("files are given up when connecting fails, and when an attempt is no longer wanted", .spec("CONN-04"))
func filesReleasedWhenNotConnected() async throws {
    let files = FakeConnectionFileAccess()
    let connector = ScriptedDatabaseConnector()
    let profile = fileProfile()
    let model = WorkspaceModel(connections: [profile], connector: connector, fileAccess: files)
    connector.failConnect(with: Boom())
    await model.connect(profile.id)
    #expect(files.calls.opened.count == 1 && files.calls.held == 0)

    connector.failConnect(with: nil)
    connector.holdNextConnect()
    let attempt = Task { await model.connect(profile.id) }
    try await waitWhile { !connector.isHoldingConnect }
    await model.disconnect(profile.id)
    connector.releaseConnect()
    await attempt.value
    #expect(files.calls.opened.count == 2 && files.calls.held == 0)
}

/// Set by a task when it starts.
private final class Flag {
    var isSet = false
}
