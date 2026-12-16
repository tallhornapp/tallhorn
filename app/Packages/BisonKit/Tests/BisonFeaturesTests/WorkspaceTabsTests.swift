import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteTestSupport
import Testing

private func makeModel(store: any WorkspaceStateStore = InMemoryWorkspaceStateStore()) -> (WorkspaceModel, UUID) {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h")
    return (
        WorkspaceModel(connections: [profile], connector: ScriptedDatabaseConnector(), stateStore: store), profile.id
    )
}

@Test("choosing a collection restores its state and lists it first in Recents", .spec("UI-03"))
func openingCollections() {
    let (model, id) = makeModel()
    model.selection = .collection(id, database: "shop", name: "users")
    model.selection = .collection(id, database: "shop", name: "orders")
    #expect(model.tabs.map(\.title) == ["orders", "users"])
    #expect(model.activeTab?.title == "orders")
    model.selection = .collection(id, database: "shop", name: "users")
    #expect(model.tabs.map(\.title) == ["users", "orders"] && model.activeTab?.title == "users")
    #expect(model.recentTabs.map(\.title) == ["users", "orders"])
    model.selection = .connection(id)  // a connection shows its summary; visited collections are kept
    #expect(model.activeTabID == nil && model.tabs.count == 2)
    #expect(model.tabs[0].namespace.description == "shop.users")
    #expect(model.tabs[0].connectionID == id)
}

@Test("a collection row selects its last section; section rows switch sections", .spec("UI-03"))
func sectionRows() throws {
    let (model, id) = makeModel()
    let kind = WorkspaceTab.Kind.collection(connection: id, database: "d", collection: "a")
    model.selection = .collection(id, database: "d", name: "a")
    #expect(model.selection == .section(id, database: "d", collection: "a", .documents))
    #expect(model.expandedCollections.contains(kind))

    model.selection = .section(id, database: "d", collection: "a", .indexes)
    #expect(model.activeTab?.section == .indexes)
    model.selection = .collection(id, database: "d", name: "b")
    model.selection = .collection(id, database: "d", name: "a")  // comes back where it was left
    #expect(model.selection == .section(id, database: "d", collection: "a", .indexes))

    // Links and agents switching sections move the highlight with them.
    let tab = try #require(model.activeTabID)
    model.setSection(.aggregation, for: tab)
    #expect(model.selection == .section(id, database: "d", collection: "a", .aggregation))
    // A section row of another collection opens that collection in that section.
    model.selection = .section(id, database: "d", collection: "c", .aggregation)
    #expect(model.activeTab?.title == "c" && model.activeTab?.section == .aggregation)
    #expect(SidebarSelection.database(id, "d").collectionKind == nil)

    // The disclosure triangle hides and shows a collection's section rows.
    model.setExpanded(false, collection: kind)
    #expect(!model.expandedCollections.contains(kind))
    model.setExpanded(true, collection: kind)
    #expect(model.expandedCollections.contains(kind))
}

@Test("only the most recent collections keep their state", .spec("UI-03"))
func recencyCap() {
    let (model, id) = makeModel()
    for index in 0...WorkspaceModel.maxTabs { model.selection = .collection(id, database: "d", name: "c\(index)") }
    #expect(model.tabs.count == WorkspaceModel.maxTabs)
    #expect(model.tabs.first?.title == "c\(WorkspaceModel.maxTabs)")
    #expect(!model.tabs.contains { $0.title == "c0" })  // the least recently used is forgotten
    #expect(model.recentTabs.count == WorkspaceModel.maxRecents)
}

@Test("forgetting the shown collection shows the next most recent; the last returns to the connection", .spec("UI-03"))
func closing() throws {
    let (model, id) = makeModel()
    for name in ["a", "b", "c"] { model.selection = .collection(id, database: "d", name: name) }
    #expect(model.tabs.map(\.title) == ["c", "b", "a"])
    model.closeTab(model.tabs[0].id)
    #expect(model.activeTab?.title == "b")
    model.closeTab(model.tabs[1].id)  // not the one shown
    #expect(model.activeTab?.title == "b" && model.tabs.count == 1)
    model.closeTab(model.tabs[0].id)
    #expect(model.tabs.isEmpty && model.activeTabID == nil)
    #expect(model.selection == .connection(id))
    model.closeTab(UUID())  // unknown: no-op
    model.activate(UUID())
}

@Test("tabs are restored on relaunch; tabs of deleted connections are dropped", .spec("UI-03"))
func restore() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("ws-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let store = FileWorkspaceStateStore(url: url)
    let (model, id) = makeModel(store: store)
    model.selection = .collection(id, database: "d", name: "a")
    model.selection = .collection(id, database: "d", name: "b")
    store.flush()

    let profile = ConnectionProfile(id: id, name: "Local", uri: "mongodb://h")
    let restored = WorkspaceModel(
        connections: [profile], connector: ScriptedDatabaseConnector(), stateStore: FileWorkspaceStateStore(url: url))
    #expect(restored.tabs.map(\.title) == ["b", "a"])
    #expect(restored.activeTab?.title == "b")
    #expect(restored.selection == .section(id, database: "d", collection: "b", .documents))

    let orphaned = WorkspaceModel(connector: ScriptedDatabaseConnector(), stateStore: FileWorkspaceStateStore(url: url))
    #expect(orphaned.tabs.isEmpty && orphaned.activeTabID == nil)

    await restored.confirmDelete(id)
    #expect(restored.tabs.isEmpty)
}

@Test("duplicate tabs saved by older builds restore as one per collection", .spec("UI-03"))
func restoreDeduplicates() {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h")
    let kind = WorkspaceTab.Kind.collection(connection: profile.id, database: "d", collection: "a")
    let first = WorkspaceTab(kind: kind, section: .indexes)
    let store = InMemoryWorkspaceStateStore(
        WorkspaceState(tabs: [first, WorkspaceTab(kind: kind)], activeTabID: first.id))
    let model = WorkspaceModel(connections: [profile], connector: ScriptedDatabaseConnector(), stateStore: store)
    #expect(model.tabs.map(\.id) == [first.id])
    #expect(model.selection == .section(profile.id, database: "d", collection: "a", .indexes))
}

@Test("an unreadable state file is ignored")
func corruptState() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("ws-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data("not json".utf8).write(to: url)
    #expect(FileWorkspaceStateStore(url: url).load() == WorkspaceState())
    let unwritable = FileWorkspaceStateStore(url: URL(fileURLWithPath: "/dev/null/nope/ws.json"))
    unwritable.save(WorkspaceState())
    unwritable.flush()  // logs, doesn't crash
    #expect(unwritable.load() == WorkspaceState())
}

@Test("query defaults read valid saved preferences and ignore invalid ones", .spec("DOC-04", "DOC-09"))
func queryDefaults() throws {
    let defaults = try #require(UserDefaults(suiteName: "bison-test-\(UUID().uuidString)"))
    #expect(QueryDefaults(defaults: defaults) == QueryDefaults())
    defaults.set(100, forKey: PreferenceKey.pageSize)
    defaults.set(30, forKey: PreferenceKey.queryTimeLimitSeconds)
    #expect(QueryDefaults(defaults: defaults) == QueryDefaults(pageSize: 100, timeLimitSeconds: 30))
    #expect(QueryDefaults(defaults: defaults).maxTimeMS == 30_000)
    defaults.set(7, forKey: PreferenceKey.pageSize)  // not an offered size
    #expect(QueryDefaults(defaults: defaults).pageSize == 50)
    defaults.set("tree", forKey: PreferenceKey.defaultView)
    #expect(QueryDefaults(defaults: defaults).viewMode == .tree)
    defaults.set("grid", forKey: PreferenceKey.defaultView)  // not a view
    #expect(QueryDefaults(defaults: defaults).viewMode == .table)
}

@Test("new documents views use the current defaults, view included", .spec("DOC-09"))
func documentsUseDefaults() async throws {
    let connector = ScriptedDatabaseConnector()
    let profile = ConnectionProfile(name: "x", uri: "mongodb://h")
    let model = WorkspaceModel(connections: [profile], connector: connector)
    model.queryDefaults = { QueryDefaults(pageSize: 20, timeLimitSeconds: 5, viewMode: .json) }
    await model.connect(profile.id)
    model.selection = .collection(profile.id, database: "qa_shop", name: "orders")
    let documents = try #require(model.activeTab.flatMap { model.documents(for: $0) })
    #expect(documents.viewMode == .json)
    await documents.reload()
    #expect(connector.calls.finds.last?.limit == 20)
    #expect(connector.calls.finds.last?.maxTimeMS == 5_000)
}

@Test("tabs remember their section and pipeline; older saved tabs default them", .spec("UI-03"))
func sectionsPersist() throws {
    let store = InMemoryWorkspaceStateStore()
    let (model, id) = makeModel(store: store)
    model.selection = .collection(id, database: "d", name: "a")
    let tab = try #require(model.activeTab)
    model.setSection(.indexes, for: tab.id)
    model.setSection(.indexes, for: tab.id)
    model.rememberPipeline("[{$match: {}}]", for: tab.id)
    model.rememberPipeline("[{$match: {}}]", for: tab.id)
    model.setSection(.aggregation, for: UUID())
    #expect(store.load().tabs.first?.section == .indexes)
    #expect(store.load().tabs.first?.pipelineText == "[{$match: {}}]")
    #expect(CollectionSection.allCases.allSatisfy { !$0.title.isEmpty })

    let legacy =
        #"{"id":"\#(UUID().uuidString)","kind":{"collection":{"connection":"\#(id.uuidString)","database":"d","collection":"c"}}}"#
    let decoded = try JSONDecoder().decode(WorkspaceTab.self, from: Data(legacy.utf8))
    #expect(decoded.section == .documents && decoded.queryText.isEmpty && decoded.pipelineText.isEmpty)
}
