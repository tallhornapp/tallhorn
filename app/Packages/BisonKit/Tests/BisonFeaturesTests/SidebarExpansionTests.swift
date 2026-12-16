import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteTestSupport
import Testing

private func makeModel() -> (WorkspaceModel, ScriptedDatabaseConnector, UUID) {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017")
    let connector = ScriptedDatabaseConnector()
    return (WorkspaceModel(connections: [profile], connector: connector), connector, profile.id)
}

private func collections(_ model: WorkspaceModel, _ id: UUID, _ database: String) -> [String]? {
    model.node(id)?.databases.first { $0.info.name == database }?.collections.value?.map(\.name)
}

@MainActor
@Test("the sidebar's disclosures change at once, and connect or load in the background", .spec("UI-02"))
func disclosuresChangeAtOnce() async throws {
    // QA F-M6-5: the change was made a turn later, so a row read itself back closed right after opening and
    // flipped open and shut (→ on the keyboard), sometimes without its children.
    let (model, _, id) = makeModel()
    model.expand(true, connection: id)
    #expect(model.expandedConnections.contains(id))
    try await waitUntil { model.node(id)?.state == .connected }

    model.expand(true, database: "qa_shop", connection: id)
    #expect(model.expandedDatabases.contains(WorkspaceModel.DatabaseKey(id, "qa_shop")))
    try await waitUntil { collections(model, id, "qa_shop") != nil }

    model.expand(false, database: "qa_shop", connection: id)
    #expect(!model.expandedDatabases.contains(WorkspaceModel.DatabaseKey(id, "qa_shop")))
    model.expand(false, connection: id)
    #expect(!model.expandedConnections.contains(id))
    #expect(model.node(id)?.state == .connected)  // closing a row doesn't disconnect
}

@MainActor
@Test("Refresh keeps open databases open and reloads their collections; closed ones forget theirs", .spec("UI-02"))
func refreshKeepsTheTree() async throws {
    // QA F-M4-3: Refresh collapsed every database, and the filter then found none of their collections.
    let (model, connector, id) = makeModel()
    await model.setExpanded(true, connection: id)
    await model.setExpanded(true, database: "qa_shop", connection: id)
    await model.setExpanded(true, database: "qa_types", connection: id)
    await model.setExpanded(false, database: "qa_types", connection: id)
    #expect(collections(model, id, "qa_types") != nil)  // loaded, but closed

    connector.setCatalog([
        "qa_shop": [CollectionInfo(name: "invoices"), CollectionInfo(name: "orders")],
        "qa_types": [CollectionInfo(name: "all_types")],
    ])
    await model.refresh(id)
    #expect(model.expandedDatabases == [WorkspaceModel.DatabaseKey(id, "qa_shop")])
    #expect(collections(model, id, "qa_shop") == ["invoices", "orders"])
    #expect(collections(model, id, "qa_types") == nil)  // forgotten until opened again

    model.filterText = "invoices"
    #expect(model.visibleConnections.first?.databases.map(\.info.name) == ["qa_shop"])
    model.filterText = ""

    // A database that's gone takes its open state with it.
    connector.setCatalog(["other": []])
    await model.refresh(id)
    #expect(model.expandedDatabases.isEmpty)
}

@MainActor
@Test("choosing a collection elsewhere reveals it in the sidebar, once its connection is open", .spec("UI-02", "UI-03"))
func selectionRevealsItsRow() async throws {
    // QA F-M4-2: a collection opened from Recents or restored at launch stayed inside a closed database.
    let (model, _, id) = makeModel()
    model.selection = .collection(id, database: "qa_shop", name: "orders")
    #expect(model.expandedConnections.isEmpty && model.expandedDatabases.isEmpty)  // revealing never connects

    await model.connect(id)
    #expect(model.expandedConnections.contains(id))
    #expect(model.expandedDatabases.contains(WorkspaceModel.DatabaseKey(id, "qa_shop")))

    model.expand(false, database: "qa_shop", connection: id)
    model.expand(false, connection: id)
    model.selection = .database(id, "qa_types")
    model.selection = .section(id, database: "qa_shop", collection: "users", .indexes)
    #expect(model.expandedConnections.contains(id))
    #expect(model.expandedDatabases.contains(WorkspaceModel.DatabaseKey(id, "qa_shop")))
}

@MainActor
@Test("a filter that matches nothing leaves no empty heading", .spec("UI-02"))
func filterWithoutResults() async {
    // QA F-M4-4: an empty "Connections" heading was all that was left.
    let (model, _, _) = makeModel()
    model.filterText = "no such thing"
    #expect(model.isFiltering && model.visibleConnections.isEmpty)
    #expect(model.connectionGroups.isEmpty)
    model.filterText = ""
    #expect(model.connectionGroups.map(\.folder) == [nil])
    let empty = WorkspaceModel(connector: ScriptedDatabaseConnector())
    #expect(empty.connectionGroups.count == 1 && empty.connectionGroups[0].connections.isEmpty)
}

@MainActor
@Test("Tab from the sidebar focuses the query of the pane on screen; Go to Sidebar comes back", .spec("NFR-09"))
func focusMovesBetweenPanes() async throws {
    // QA F-M16-1: from the sidebar, the keyboard couldn't reach the detail pane.
    let (model, _, id) = makeModel()
    await model.connect(id)
    model.selection = .collection(id, database: "qa_shop", name: "orders")
    let ordersTab = try #require(model.activeTab)
    let documents = try #require(model.documents(for: ordersTab))
    model.focusDetail()
    #expect(model.detailFocusRequest == 1 && documents.filterFocusRequest == 1)

    model.selection = .section(id, database: "qa_shop", collection: "orders", .aggregation)
    let aggregationTab = try #require(model.activeTab)
    let aggregation = try #require(model.aggregation(for: aggregationTab))
    model.focusDetail()
    #expect(aggregation.editorFocusRequest == 1)
    #expect(aggregation.stageFocusRequests.isEmpty)  // no stages yet

    model.selection = .database(id, "qa_types")
    #expect(model.focusDetail())  // the overview watches the request itself
    #expect(model.detailFocusRequest == 3)
    model.selection = .queryBuilder
    #expect(model.focusDetail() && model.detailFocusRequest == 4)
    model.focusSidebar()
    #expect(model.sidebarFocusRequest == 1)

    // Panes with nothing to focus let Tab go on (QA review R5: it was swallowed and focus stayed in the list).
    model.selection = .section(id, database: "qa_shop", collection: "orders", .indexes)
    #expect(!model.focusDetail())
    model.selection = .dashboard("Ops")
    #expect(!model.focusDetail())
    await model.disconnect(id)
    model.selection = .connection(id)
    #expect(!model.focusDetail())
    model.selection = .database(id, "qa_types")
    #expect(!model.focusDetail())
    model.selection = nil
    #expect(!model.focusDetail())
    #expect(model.detailFocusRequest == 4)
}

@MainActor
@Test("a selection's row is listed once its connection, database and collection are open and loaded", .spec("UI-02"))
func selectionIsListed() async {
    let (model, _, id) = makeModel()
    let orders = SidebarSelection.collection(id, database: "qa_shop", name: "orders")
    let documents = SidebarSelection.section(id, database: "qa_shop", collection: "orders", .documents)
    #expect(model.isListed(.queryBuilder) && model.isListed(.dashboard("Sales")) && model.isListed(.connection(id)))
    #expect(!model.isListed(.connection(UUID())))
    #expect(!model.isListed(.database(id, "qa_shop")))  // the connection is closed

    await model.setExpanded(true, connection: id)
    #expect(model.isListed(.database(id, "qa_shop")))
    #expect(!model.isListed(orders))  // its database is closed

    await model.setExpanded(true, database: "qa_shop", connection: id)
    #expect(model.isListed(orders))
    #expect(!model.isListed(.collection(id, database: "qa_shop", name: "missing")))
    #expect(!model.isListed(documents))  // the collection is closed
    model.setExpanded(true, collection: .collection(connection: id, database: "qa_shop", collection: "orders"))
    #expect(model.isListed(documents))
}
