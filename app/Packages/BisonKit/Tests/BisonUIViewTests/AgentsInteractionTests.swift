import AppKit
import BisonAXID
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import MCPAudit
import MCPPolicy
import SnapshotTesting
import SuiteCore
import SuiteKeychain
import SuiteStorage
import SuiteTestSupport
import SwiftUI
import Synchronization
import Testing

@testable import BisonUI

@MainActor
private func snapshot(
    _ view: some View, _ name: String, _ appearance: SnapshotAppearance, size: CGSize, testName: String = #function
) {
    assertHostedSnapshot(
        of: view, size: size, appearance: appearance, as: .image(precision: 0.99, perceptualPrecision: 0.98),
        named: "\(name)-\(appearance.rawValue)", testName: testName)
}

private let writer = ConnectionProfile(name: "Writer", uri: "mongodb://h", agentLevel: .readWrite)

private func isolatedDefaults() throws -> UserDefaults {
    let name = "bison.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defaults.removePersistentDomain(forName: name)
    return defaults
}

/// Agent access on a workspace with one connection agents may write to; running when `enabled`.
@MainActor
private func agentsHost(
    presenter: any ConfirmationPresenter = DenyAllPresenter(), enabled: Bool = true
) async throws -> (AgentsHost, WorkspaceModel) {
    let workspace = WorkspaceModel(connections: [writer], connector: ScriptedDatabaseConnector())
    let host = AgentsHost(
        workspace: workspace,
        auditStore: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)),
        keychain: InMemoryKeychainClient(), defaults: try isolatedDefaults(), presenter: presenter)
    if enabled {
        host.preferences.isEnabled = true
        await host.apply()
    }
    return (host, workspace)
}

/// Holds every approval prompt until the test answers it.
nonisolated private final class HoldingPresenter: ConfirmationPresenter {
    private let waiting = Mutex<[CheckedContinuation<ConfirmationAnswer, Never>]>([])
    var count: Int { waiting.withLock { $0.count } }

    func present(_ request: ConfirmationRequest, principal: Principal) async -> ConfirmationAnswer {
        await withCheckedContinuation { continuation in waiting.withLock { $0.append(continuation) } }
    }

    func answerAll(_ answer: ConfirmationAnswer) {
        waiting.withLock { list in
            list.forEach { $0.resume(returning: answer) }
            list.removeAll()
        }
    }
}

/// One stateless (2026-07-28) tools/call, as an agent sends it.
@discardableResult
private func call(_ host: AgentsHost, _ tool: String, _ arguments: [String: Any]) async throws -> String {
    var request = URLRequest(url: try #require(await host.serverURL))
    // A full parallel run can queue the call behind a minute of main-actor tests; the default 60 s timed out.
    request.timeoutInterval = 600
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    request.setValue("Bearer \(await host.token)", forHTTPHeaderField: "Authorization")
    let meta: [String: Any] = [
        "io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": [:],
        "io.modelcontextprotocol/clientInfo": ["name": "Test Agent", "version": "1"],
    ]
    let body: [String: Any] = [
        "jsonrpc": "2.0", "id": 1, "method": "tools/call",
        "params": ["name": tool, "arguments": arguments, "_meta": meta],
    ]
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    let (data, _) = try await URLSession.shared.data(for: request)
    return String(decoding: data, as: UTF8.self)
}

@MainActor
private func stop(_ host: AgentsHost) async {
    host.preferences.isEnabled = false
    await host.apply()
}

private let paneSize = CGSize(width: 620, height: 780)

@MainActor
@Test(
    "Settings ▸ Agents warns when a default redaction pattern is removed; Restore Defaults puts it back",
    .tags(.snapshot), .spec("MCP-03"), arguments: SnapshotAppearance.allCases)
func removedDefaultPatternWarning(appearance: SnapshotAppearance) async throws {
    let (agents, _) = try await agentsHost(enabled: false)
    agents.preferences.redactionPatterns = Redactor.commonSecretPatterns.filter { $0 != "*token*" } + ["email"]
    #expect(agents.preferences.removedDefaultPatterns == ["*token*"])
    snapshot(AgentsSettingsPane(agents: agents), "removedDefault", appearance, size: CGSize(width: 620, height: 860))

    let pane = await hostView(AgentsSettingsPane(agents: agents), size: paneSize, appearance: appearance)
    press(AXID.Agents.restoreDefaultPatterns, in: pane)
    #expect(agents.preferences.removedDefaultPatterns.isEmpty)
    #expect(agents.preferences.redactionPatterns.contains("email"))  // the user's own pattern stays
    await settle(pane)
    #expect(hostedElement(AXID.Agents.restoreDefaultPatterns, in: pane) == nil)
}

@MainActor
@Test(
    "redaction patterns typed in Settings are applied when the field loses focus", .spec("MCP-03"),
    .timeLimit(.minutes(3)))
func redactionPatternsCommitOnBlur() async throws {
    let (agents, _) = try await agentsHost(enabled: false)
    let pane = await hostView(AgentsSettingsPane(agents: agents), size: paneSize, appearance: .light)
    let editor = try #require(typeText("\nsession*", into: AXID.Agents.redactionPatterns, in: pane))
    // Typing applies nothing, so a new line can be started.
    #expect(!agents.preferences.redactionPatterns.contains("session*"))
    await settle(pane)  // the field has focus, as SwiftUI sees it
    editor.window?.makeFirstResponder(nil)
    try await waitUntil { agents.preferences.redactionPatterns.last == "session*" }
    #expect(agents.preferences.removedDefaultPatterns.isEmpty)
}

@MainActor
@Test("the access token is masked until Show, and Regenerate… asks before replacing it", .spec("MCP-13"))
func accessTokenControls() async throws {
    let (agents, _) = try await agentsHost()
    let token = agents.token
    #expect(!token.isEmpty)
    let pane = await hostView(AgentsSettingsPane(agents: agents), size: paneSize, appearance: .light)
    let masked = String(repeating: "•", count: 16)
    #expect(shows(masked, in: pane) && !shows(token, in: pane))

    press(label: "Show", in: pane)
    await settle(pane)
    #expect(shows(token, in: pane))
    press(label: "Hide", in: pane)
    await settle(pane)
    #expect(shows(masked, in: pane) && !shows(token, in: pane))

    press(label: "Regenerate…", in: pane)
    await settle(pane)
    #expect(agents.token == token)  // only after the user confirms
    await stop(agents)
}

@MainActor
@Test("Settings ▸ Agents says when the port had to move, until Dismiss", .spec("MCP-13"), .timeLimit(.minutes(3)))
func movedPortNoticeIsDismissed() async throws {
    let (agents, _) = try await agentsHost(enabled: false)
    let move = AgentPreferences.PortMove(from: 53725, to: 51289)
    agents.preferences.portMove = move
    let pane = await hostView(AgentsSettingsPane(agents: agents), size: paneSize, appearance: .light)
    #expect(shows("The agent address changed", in: pane))
    #expect(shows(AgentsSettingsPane.portMoveDetail(move), in: pane))

    press(AXID.Agents.dismissPortMove, in: pane)
    #expect(agents.portMove == nil)
    await settle(pane)
    #expect(!shows("The agent address changed", in: pane))
}

@MainActor
@Test("Connect a Client… opens the setup for this server", .spec("MCP-14"))
func connectAClientOpensSetup() async throws {
    let (agents, _) = try await agentsHost()
    let pane = await hostView(AgentsSettingsPane(agents: agents), size: paneSize, appearance: .light)
    let before = openWindows()
    press(AXID.Agents.connectClient, in: pane)
    await settle(pane)
    let port = try #require(agents.serverURL?.port)
    let sheet = try #require(presented(containing: AXID.Agents.clientSetup, showing: "\(port)", since: before))
    // The client picker is there, so the server is running and its address known; the token stays masked.
    #expect(hostedElement(AXID.Agents.clientPicker, in: sheet) != nil)
    #expect(!hostedElements(in: sheet).contains { $0.text.contains(agents.token) })
    await stop(agents)
}

@MainActor
@Test(
    "a request waiting for approval badges the agents button and is listed in its feed", .tags(.snapshot),
    .spec("MCP-42", "UI-07"), .timeLimit(.minutes(3)))
func pendingApprovalBadgeAndFeed() async throws {
    let presenter = HoldingPresenter()
    let (agents, _) = try await agentsHost(presenter: presenter)
    let write = Task {
        try await call(
            agents, "insert_documents",
            ["connection": writer.id.uuidString, "database": "shop", "collection": "users", "documents": [["a": 1]]])
    }
    try await waitUntil { !agents.pendingApprovals.isEmpty }

    let button = await hostView(
        AgentsStatusButton(agents: agents), size: CGSize(width: 60, height: 40), appearance: .light)
    let status = try #require(hostedElement(AXID.Agents.toolbar, in: button))
    #expect(status.value == "Agent access is on · some connections allow writes · 1 request waiting for approval")
    for appearance in SnapshotAppearance.allCases {
        snapshot(AgentsStatusButton(agents: agents), "badge", appearance, size: CGSize(width: 60, height: 40))
    }
    let feed = await hostView(AgentsFeed(agents: agents), size: CGSize(width: 380, height: 200), appearance: .light)
    #expect(hostedElements(in: feed).contains { $0.text.contains("Allow Test Agent to insert") })

    await yieldUntil { presenter.count != 0 }
    presenter.answerAll(.deny)
    _ = try await write.value
    try await waitUntil { agents.pendingApprovals.isEmpty && !agents.recentCalls.isEmpty }
    // Answered, it leaves the waiting list and shows as a recent call, refused.
    let answered = await hostView(AgentsFeed(agents: agents), size: CGSize(width: 380, height: 200), appearance: .light)
    let labels = hostedElements(in: answered).map(\.text)
    #expect(!labels.contains { $0.contains("Allow Test Agent to insert") })
    #expect(labels.contains { $0.hasPrefix("insert_documents, Rejected") })
    await stop(agents)
}

@MainActor
@Test(
    "a paused agent gets a banner in the main window, and Let It Continue ends the pause", .spec("MCP-24"),
    .timeLimit(.minutes(3)))
func pausedAgentBannerInMainWindow() async throws {
    let (agents, workspace) = try await agentsHost()
    for _ in 0..<6 {
        try await call(agents, "find", ["connection": "nope", "database": "d", "collection": "c"])
    }
    try await waitUntil { agents.pausedClient != nil }
    let window = await hostView(
        MainWindow(model: workspace, agents: agents), size: CGSize(width: 1000, height: 620), appearance: .light)
    let banner = try #require(hostedElement(AXID.Agents.pausedBanner, in: window))
    #expect(banner.label == "Agent paused")
    press(AXID.Agents.resumePaused, in: window)
    #expect(agents.pausedClient == nil)
    let resumed = try await call(agents, "list_connections", [:])
    #expect(!resumed.contains("limit_exceeded"))
    await stop(agents)
}

@MainActor
@Test("Agent Activity's Connection filter offers each connection and shows the one it filters to", .spec("MCP-41"))
func auditConnectionFilter() async throws {
    let reporting = UUID()
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    let model = AuditLogModel(store: store, connectionNames: { [(writer.id, "Writer"), (reporting, "Reporting")] })
    await model.reload()
    let window = await hostView(AuditLogWindow(model: model), size: CGSize(width: 900, height: 500), appearance: .light)
    func filter() -> String? { popUps(in: window).first { $0.label == "Connection" }?.value }
    #expect(filter() == "All Connections" && !model.isFiltered)
    for (id, name) in [(writer.id, "Writer"), (reporting, "Reporting")] {
        model.connectionFilter = id
        await settle(window)
        #expect(filter() == name && model.isFiltered)
    }
}
