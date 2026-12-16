import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SnapshotTesting
import SuiteCore
import SuiteKeychain
import SuiteTestSupport
import SwiftUI
import Testing

@testable import BisonUI

@MainActor
private func snapshot(_ view: some View, _ name: String, size: CGSize, testName: String = #function) {
    assertHostedSnapshot(
        of: view, size: size, appearance: .light, as: .image(precision: 0.99, perceptualPrecision: 0.98), named: name,
        testName: testName)
}

private let local = ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017")

/// A connected workspace with `qa_shop.orders` open in a tab. Every collection is empty, so the Documents section
/// settles on its empty state instead of racing the grid build.
@MainActor
private func openCollection() async throws -> (WorkspaceModel, WorkspaceTab, DocumentsModel) {
    let model = WorkspaceModel(connections: [local], connector: ScriptedDatabaseConnector(documents: [:]))
    await model.connect(local.id)
    model.selection = .collection(local.id, database: "qa_shop", name: "orders")
    let tab = try #require(model.activeTab)
    let documents = try #require(model.documents(for: tab))
    await documents.reload()
    return (model, tab, documents)
}

@MainActor
@Test(
    "a collection shows its Documents, Aggregation or Indexes section", .tags(.snapshot),
    .spec("UI-03", "AGG-01", "IDX-01"))
func collectionSections() async throws {
    let (model, tab, documents) = try await openCollection()
    #expect(tab.section == .documents)
    let size = CGSize(width: 900, height: 420)
    snapshot(CollectionView(workspace: model, tab: tab, documents: documents), "documents", size: size)

    model.setSection(.aggregation, for: tab.id)
    let aggregationTab = try #require(model.activeTab)
    #expect(aggregationTab.section == .aggregation)
    #expect(model.aggregation(for: aggregationTab)?.draft.stages.isEmpty == true)
    snapshot(CollectionView(workspace: model, tab: aggregationTab, documents: documents), "aggregation", size: size)

    model.setSection(.indexes, for: tab.id)
    let indexesTab = try #require(model.activeTab)
    let indexes = try #require(model.indexes(for: indexesTab))
    await indexes.refresh()
    #expect(indexes.indexes.value?.map(\.name) == ["_id_"])
    snapshot(CollectionView(workspace: model, tab: indexesTab, documents: documents), "indexes", size: size)
}

@MainActor
@Test("the grid's column layout is kept per connection and collection", .spec("DOC-01"))
func columnLayoutKey() async throws {
    let (model, tab, _) = try await openCollection()
    #expect(CollectionView.columnLayoutKey(tab) == "documents.\(local.id.uuidString).qa_shop.orders")
    model.selection = .collection(local.id, database: "qa_shop", name: "users")
    let users = try #require(model.activeTab)
    #expect(CollectionView.columnLayoutKey(users) != CollectionView.columnLayoutKey(tab))
}

@MainActor
@Test("a section whose connection closed says it isn't connected", .tags(.snapshot), .spec("UI-03"))
func collectionSectionsWithoutClient() async throws {
    let (model, tab, documents) = try await openCollection()
    model.setSection(.indexes, for: tab.id)
    var closed = try #require(model.activeTab)
    await model.disconnect(local.id)
    #expect(model.indexes(for: closed) == nil && model.aggregation(for: closed) == nil)
    let size = CGSize(width: 600, height: 120)
    snapshot(CollectionView(workspace: model, tab: closed, documents: documents), "indexesClosed", size: size)
    closed.section = .aggregation
    snapshot(CollectionView(workspace: model, tab: closed, documents: documents), "aggregationClosed", size: size)
}

@MainActor
@Test("the menu bar commands build for every workspace state", .spec("UI-02", "UI-03"))
func menuCommands() async throws {
    let (model, _, _) = try await openCollection()
    // The command builders run their content eagerly; enablement itself is covered in WorkspaceModelTests.
    _ = BisonCommands(workspace: model).body
    model.selection = nil
    #expect(model.selectedConnection == nil && !model.canConnectSelection)
    _ = BisonCommands(workspace: model).body
}

@MainActor
@Test("without its database the Agent Activity window explains why it's empty", .spec("UI-07"))
func scenesWithoutAuditStore() {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bison-scenes-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let workspace = WorkspaceModel(connector: ScriptedDatabaseConnector())
    let agents = AgentsHost(
        workspace: workspace, auditStore: nil, keychain: InMemoryKeychainClient(), presenter: DenyAllPresenter())
    let environment = AppEnvironment(
        configuration: LaunchConfiguration(mode: .uiTest, dataDirectory: dir), workspace: workspace, agents: agents,
        queryBuilder: QueryBuilderModel(workspace: workspace, store: InMemorySavedQueries()),
        dashboards: DashboardsModel(workspace: workspace, library: DashboardLibrary(store: InMemoryDashboards())))
    #expect(environment.agents.auditStore == nil)
    #expect(!environment.configuration.animationsEnabled)
    _ = BisonScenes(environment: environment).body
    #expect(SceneID.audit == "audit")
}
