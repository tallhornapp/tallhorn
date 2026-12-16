import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import MCPAudit
import SnapshotTesting
import SuiteCore
import SuiteKeychain
import SuiteStorage
import SuiteTestSupport
import SwiftUI
import Testing

@testable import BisonUI

private let orders = MongoNamespace(database: "qa_shop", collection: "orders")

@MainActor
private func snapshot(_ view: some View, _ name: String, size: CGSize, testName: String = #function) {
    assertHostedSnapshot(
        of: view, size: size, appearance: .light, as: .image(precision: 0.99, perceptualPrecision: 0.98),
        named: name, testName: testName)
}

/// A running host whose only connection lets agents write, so the robot shows its warning tint.
@MainActor
private func writableHost() async throws -> AgentsHost {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h", agentLevel: .readWrite)
    let workspace = WorkspaceModel(connections: [profile], connector: ScriptedDatabaseConnector())
    let name = "bison.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name) ?? .standard
    defaults.removePersistentDomain(forName: name)
    let host = AgentsHost(
        workspace: workspace,
        auditStore: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)),
        keychain: InMemoryKeychainClient(), defaults: defaults, presenter: DenyAllPresenter())
    host.preferences.isEnabled = true
    await host.apply()
    return host
}

@Test("the robot's tint and description differ for off, read-only and read-write agent access", .spec("MCP-42"))
func indicatorPresentation() {
    let all: [AgentIndicator] = [.off, .readOnly, .readWrite]
    #expect(Set(all.map(\.summary)).count == all.count)
    #expect(AgentIndicator.readOnly.tint == .green && AgentIndicator.readWrite.tint == .orange)
    #expect(AgentIndicator.off.tint == .secondary)
}

@MainActor
@Test("the robot glyph in each tint", .tags(.snapshot), .spec("MCP-42"))
func robotGlyphs() {
    let row = HStack(spacing: 16) {
        ForEach([AgentIndicator.off, .readOnly, .readWrite], id: \.self) { indicator in
            RobotGlyph().foregroundStyle(indicator.tint).frame(width: 32, height: 32)
        }
    }
    .padding()
    snapshot(row, "glyphs", size: CGSize(width: 160, height: 64))
}

@MainActor
@Test("the documents and aggregation status bars end with the agent robot", .tags(.snapshot), .spec("MCP-42"))
func statusBarsShowTheRobot() async throws {
    let host = try await writableHost()
    #expect(host.indicator == .readWrite)
    // A filter that matches nothing settles on the no-matches state (which keeps the status bar) instead of racing
    // the grid build; an empty collection would show only its empty state.
    let client = try await ScriptedDatabaseConnector(documents: [:]).connect(
        to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let documents = DocumentsModel(namespace: orders, client: client, clock: TestClock())
    documents.draft.filter = "{ status: 'none' }"
    await documents.run()
    snapshot(DocumentsView(model: documents).environment(host), "documents", size: CGSize(width: 820, height: 200))

    let aggregation = AggregationModel(namespace: orders, client: client, clock: TestClock())
    #expect(aggregation.open(pipelineText: "[{ $match: {} }]"))
    snapshot(
        AggregationView(model: aggregation).environment(host), "aggregation", size: CGSize(width: 820, height: 200))
    host.preferences.isEnabled = false
    await host.apply()
}
