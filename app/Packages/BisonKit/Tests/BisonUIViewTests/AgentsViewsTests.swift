import AppKit
import BisonDomain
import BisonTestSupport
import Foundation
import MCPAppKitUI
import MCPAudit
import MCPPolicy
import SnapshotTesting
import SuiteCore
import SuiteDesign
import SuiteKeychain
import SuiteStorage
import SuiteTestSupport
import SwiftUI
import Testing
import UserNotifications

@testable import BisonFeatures
@testable import BisonUI

@MainActor
private func snapshot(_ view: some View, _ name: String, size: CGSize, testName: String = #function) {
    assertHostedSnapshot(
        of: view, size: size, appearance: .light, as: .image(precision: 0.99, perceptualPrecision: 0.98),
        named: name, testName: testName)
}

private func isolatedDefaults() -> UserDefaults {
    let name = "bison.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name) ?? .standard
    defaults.removePersistentDomain(forName: name)
    return defaults
}

@MainActor
private func makeHost(enabled: Bool) async throws -> AgentsHost {
    let workspace = WorkspaceModel(
        connections: [ConnectionProfile(name: "Local", uri: "mongodb://h")], connector: ScriptedDatabaseConnector())
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    let host = AgentsHost(
        workspace: workspace, auditStore: store, keychain: InMemoryKeychainClient(), defaults: isolatedDefaults(),
        presenter: DenyAllPresenter())
    if enabled {
        host.preferences.isEnabled = true
        await host.apply()
    }
    return host
}

private func record(_ decision: AuditDecision, tool: String = "find") -> AuditRecord {
    AuditRecord(
        timestamp: Date(timeIntervalSince1970: 1_790_000_000), clientName: "Claude Code", transport: "http",
        namespace: "qa_shop.orders", method: "tools/call", tool: tool, arguments: #"{"filter":{}}"#,
        decision: decision, itemCount: 3, durationMilliseconds: 12)
}

@MainActor
@Test(
    "Settings ▸ Agents shows the switch, token and safety options, off and running", .tags(.snapshot), .spec("MCP-01"))
func agentsSettingsPane() async throws {
    let off = try await makeHost(enabled: false)
    snapshot(AgentsSettingsPane(agents: off), "off", size: CGSize(width: 620, height: 720))
    let running = try await makeHost(enabled: true)
    // The port and token change per run; the view itself is what the snapshot checks.
    _ = snapshotHost(AgentsSettingsPane(agents: running), size: CGSize(width: 620, height: 720), appearance: .dark)
    #expect(running.serverURL != nil)
    running.preferences.isEnabled = false
    await running.apply()
    _ = snapshotHost(SettingsRoot(agents: running), size: CGSize(width: 620, height: 500), appearance: .light)
}

@MainActor
@Test("a start failure shows its reason in the Agents pane")
func agentsSettingsFailure() async throws {
    let workspace = WorkspaceModel(connections: [], connector: ScriptedDatabaseConnector())
    let host = AgentsHost(
        workspace: workspace, auditStore: nil, keychain: InMemoryKeychainClient(), defaults: isolatedDefaults(),
        presenter: DenyAllPresenter())
    host.preferences.isEnabled = true
    await host.apply()
    snapshot(AgentsSettingsPane(agents: host), "failed", size: CGSize(width: 620, height: 720))
}

@MainActor
@Test(
    "the toolbar feed lists recent calls, and every decision has a symbol, color and title", .tags(.snapshot),
    .spec("MCP-42"))
func agentsFeed() async throws {
    let host = try await makeHost(enabled: false)
    snapshot(AgentsFeed(agents: host), "empty", size: CGSize(width: 380, height: 120))
    _ = snapshotHost(AgentsStatusButton(agents: host), size: CGSize(width: 60, height: 40), appearance: .light)
    snapshot(
        VStack { ForEach(AuditDecision.allCases, id: \.self) { AuditRow(record: record($0)) } }.padding().frame(
            width: 380), "rows", size: CGSize(width: 380, height: 340))
    #expect(Set(AuditDecision.allCases.map(AuditRow.symbol)).count == AuditDecision.allCases.count)
    #expect(Set(AuditDecision.allCases.map(AuditRow.title)).count == AuditDecision.allCases.count)
    #expect(AuditRow.color(.error) == .red && AuditRow.color(.allowed) == .green)
    // A stopped change never reads like a plain cancel.
    #expect(AuditRow.title(.interrupted) == "Cancelled while running" && AuditRow.color(.interrupted) == .orange)

    // What agents name (a tool, a namespace) can't stack marks over the row or reorder it with bidi controls.
    let stacked = String(repeating: "\u{0301}", count: 120)
    let hostile = AuditRecord(
        timestamp: Date(timeIntervalSince1970: 1_790_000_000), clientName: "Claude Code", transport: "http",
        namespace: "qa\u{202E}pohs.orders", method: "tools/call",
        tool: "find\(stacked)\u{202E}" + String(repeating: "x", count: 300), arguments: "{\"a\":\"\u{202E}b\"}",
        decision: .deniedByPolicy)
    #expect(hostile.displayTool.unicodeScalars.count <= 64 && !hostile.displayTool.contains("\u{202E}"))
    snapshot(
        AuditRow(record: hostile).padding().frame(width: 380), "untrustedText", size: CGSize(width: 380, height: 60))
}

@MainActor
@Test(
    "at its default size the Agent Activity table needs no sideways scrolling, each header whole", .spec("MCP-41"),
    .timeLimit(.minutes(3)))
func auditWindowColumnsFit() async throws {
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    for decision in [AuditDecision.allowed, .deniedByPolicy] { _ = try await store.append(record(decision)) }
    let model = AuditLogModel(store: store)
    await model.reload()
    let host = await hostView(AuditLogWindow(model: model), size: AuditLogWindow.defaultSize)
    func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
    let table = try #require(descendants(host).compactMap { $0 as? NSTableView }.first)
    let clip = try #require(table.enclosingScrollView?.contentView)
    #expect(table.frame.width <= clip.bounds.width + 0.5, "the table scrolls sideways: \(table.frame.width)")
    for column in table.tableColumns {
        #expect(column.headerCell.cellSize.width <= column.width + 0.5, "\(column.title) is cut off")
    }
}

@MainActor
@Test("the Agent Activity window lists and details records", .spec("MCP-41"), .timeLimit(.minutes(3)))
func auditWindow() async throws {
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    for decision in [AuditDecision.allowed, .deniedByPolicy] { _ = try await store.append(record(decision)) }
    let model = AuditLogModel(store: store)
    await model.reload()
    #expect(model.records.value?.count == 2)
    // The table itself is hosted, not compared: SwiftUI's Table settles column widths a few points differently under
    // a loaded test run. The empty state below is stable and is compared.
    _ = snapshotHost(AuditLogWindow(model: model), size: CGSize(width: 900, height: 500), appearance: .light)
    model.selection = model.records.value?.first?.id
    _ = snapshotHost(AuditLogWindow(model: model), size: CGSize(width: 900, height: 500), appearance: .light)
    // A failed export shows its reason in the window's toolbar row.
    await model.exportCSV(to: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/activity.csv"))
    #expect(model.exportProblem != nil)
    _ = snapshotHost(AuditLogWindow(model: model), size: CGSize(width: 900, height: 500), appearance: .light)

    // Filters change the key the window reloads on; no Apply button.
    let before = model.filters
    #expect(!model.isFiltered)
    model.clientFilter = "nobody"
    #expect(model.filters != before && model.isFiltered)
    await model.reload()
    // A hosted window's own live-filter reload may supersede this one; wait for the filtered result.
    try await waitWhile { model.records.value?.isEmpty != true }
    _ = snapshotHost(AuditLogWindow(model: model), size: CGSize(width: 900, height: 500), appearance: .light)

    let empty = AuditLogModel(
        store: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)))
    await empty.reload()
    snapshot(AuditLogWindow(model: empty), "empty", size: CGSize(width: 900, height: 500))
}

@MainActor
@Test("Connect a Client shows masked setup per client, or why it can't", .tags(.snapshot), .spec("MCP-14"))
func clientSetupSheet() {
    let model = ClientSetupModel(
        serverURL: URL(string: "http://127.0.0.1:4100/mcp"), token: "abcDEF123-_abcDEF123-_abcDEF123")
    snapshot(ClientSetupSheet(model: model), "claudeCode", size: CGSize(width: 640, height: 520))
    model.client = .cursor
    snapshot(ClientSetupSheet(model: model), "cursor", size: CGSize(width: 640, height: 520))
    let configured = model.updatedConfig("{}")
    _ = snapshotHost(ClientSetupSheet(model: model), size: CGSize(width: 640, height: 520), appearance: .light)
    // Adding to a file that already has Bison's entry says so instead of "Saved".
    _ = configured.map { model.updatedConfig($0.text) }
    #expect(model.fileResult.flatMap { try? $0.get() } == .configured)
    _ = snapshotHost(ClientSetupSheet(model: model), size: CGSize(width: 640, height: 520), appearance: .light)
    _ = model.updatedConfig("{ nope")
    _ = snapshotHost(ClientSetupSheet(model: model), size: CGSize(width: 640, height: 520), appearance: .light)
    model.client = .claudeDesktop
    _ = snapshotHost(ClientSetupSheet(model: model), size: CGSize(width: 640, height: 520), appearance: .dark)
    snapshot(
        ClientSetupSheet(model: ClientSetupModel(serverURL: nil, token: "")), "off",
        size: CGSize(width: 640, height: 520))
}

@MainActor
@Test("prefill links show exactly what will be filled in, with a JavaScript warning", .tags(.snapshot), .spec("MCP-15"))
func linkPrefillSheet() throws {
    let namespace = try BisonNamespace(connectionID: UUID(), database: "qa_shop", collection: "orders")
    let pending = PendingLink(
        link: .prefillQuery(try QueryPrefill(namespace: namespace, draft: QueryDraft(filter: #"{ $where: "1" }"#))),
        destination: "Local · qa_shop.orders", text: #"filter: { $where: "1" }"#, mentionsServerSideJavaScript: true)
    snapshot(
        LinkPrefillSheet(pending: pending, confirm: {}, cancel: {}), "query", size: CGSize(width: 520, height: 320))
}

@MainActor
@Test("the connection editor's Agents section caps production at Read", .tags(.snapshot), .spec("MCP-04"))
func editorAgentsSection() {
    let workspace = WorkspaceModel(connections: [], connector: ScriptedDatabaseConnector())
    let editor = ConnectionEditorModel()
    editor.section = .agents
    editor.agentLevel = .readWrite
    snapshot(
        ConnectionEditorSheet(editor: editor, workspace: workspace), "agents", size: CGSize(width: 620, height: 600))
    editor.environment = .production
    snapshot(
        ConnectionEditorSheet(editor: editor, workspace: workspace), "agentsProduction",
        size: CGSize(width: 620, height: 600))
    #expect(AgentLevel.allCases.map(\.explanation).allSatisfy { !$0.isEmpty })
    editor.environment = .none
    editor.limitsAgentDatabases = true
    editor.agentDatabasesText = "sales\nanalytics"
    snapshot(
        ConnectionEditorSheet(editor: editor, workspace: workspace), "agentsDatabases",
        size: CGSize(width: 620, height: 600))
}

@MainActor
@Test("a paused client gets a banner with Let It Continue and Dismiss", .tags(.snapshot), .spec("MCP-24"))
func pausedClientBanner() {
    var resumed = false
    var dismissed = false
    let until = Date(timeIntervalSince1970: 1_790_000_000)
    // A fixed zone and locale: the snapshot mustn't depend on where it runs.
    let banner = PausedClientBanner(
        paused: AgentsHost.PausedClient(clientName: "Claude Code", until: until, key: "http|t|-"),
        resume: { resumed = true }, dismiss: { dismissed = true },
        timeZone: TimeZone(identifier: "UTC") ?? .gmt, locale: Locale(identifier: "en_US"))
    snapshot(banner, "banner", size: CGSize(width: 900, height: 44))
    banner.resume()
    banner.dismiss()
    #expect(resumed && dismissed)
}

@MainActor
@Test("requests waiting for approval are listed in the feed", .tags(.snapshot), .spec("MCP-42"))
func pendingApprovalRows() {
    let approvals = [
        PendingApproval(
            id: UUID(), clientName: "Claude Code", title: "Allow Claude Code to delete 3 documents?",
            startedAt: Date(timeIntervalSince1970: 1_790_000_000))
    ]
    snapshot(
        VStack(alignment: .leading) { PendingApprovalRows(approvals: approvals) }.padding(), "pending",
        size: CGSize(width: 380, height: 90))
}

/// Stands in for `UNUserNotificationCenter`, which needs an app bundle.
private final class FakeNotificationCenter: SystemNotificationCenterAPI {
    weak var delegate: (any UNUserNotificationCenterDelegate)?
    private(set) var categories: Set<UNNotificationCategory> = []
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool { true }
    func setNotificationCategories(_ categories: Set<UNNotificationCategory>) { self.categories = categories }
    func add(_ request: UNNotificationRequest) async throws {}
    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {}
    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {}
}

@MainActor
@Test("agent access starts with the app, not with the main window", .spec("MCP-01", "MCP-13"))
func agentsStartAtLaunch() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "bison-launch-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let configuration = LaunchConfiguration(
        mode: .qa, dataDirectory: directory,
        agentAccess: AgentAccessHook(token: String(repeating: "t", count: 40), port: 0, confirmation: .always))
    let environment = AppEnvironment.withAgentUI(
        configuration: configuration, notificationCenter: FakeNotificationCenter())
    // No window has appeared: composing the app is enough.
    await environment.agents.settled()
    #expect(environment.agents.serverURL != nil)
    environment.agents.preferences.isEnabled = false
    await environment.agents.apply()
}

@MainActor
@Test("Settings says when agent requests couldn't be saved to Agent Activity", .spec("MCP-40"), .timeLimit(.minutes(3)))
func incompleteAuditLogIsShown() async throws {
    let workspace = WorkspaceModel(connections: [], connector: ScriptedDatabaseConnector())
    // No audit table: every record fails to save.
    let host = AgentsHost(
        workspace: workspace, auditStore: AuditStore(database: try AppDatabase.inMemory(migrations: [])),
        keychain: InMemoryKeychainClient(), defaults: isolatedDefaults(), presenter: DenyAllPresenter())
    host.preferences.isEnabled = true
    await host.apply()
    var request = URLRequest(url: try #require(host.serverURL))
    // A full parallel run can queue the call behind a minute of main-actor tests; the default 60 s timed out.
    request.timeoutInterval = 600
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("Bearer \(host.token)", forHTTPHeaderField: "Authorization")
    request.httpBody = Data(
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_connections","arguments":{},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
            .utf8)
    _ = try await URLSession.shared.data(for: request)
    try await waitWhile { host.droppedAuditRecords == 0 }
    #expect(
        AgentsSettingsPane.incompleteLogWarning(dropped: host.droppedAuditRecords)
            == "1 agent request couldn't be saved to Agent Activity, so the log is incomplete.")
    #expect(AgentsSettingsPane.incompleteLogWarning(dropped: 0) == nil)
    // The count outlives the server: Settings keeps saying so once agents are off (and its address no longer
    // changes the picture).
    host.preferences.isEnabled = false
    await host.apply()
    snapshot(AgentsSettingsPane(agents: host), "incomplete", size: CGSize(width: 620, height: 760))
}

@MainActor
@Test("the app composes the approval panel, and notifications only outside tests", .spec("MCP-21"))
func composition() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "bison-compose-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let center = FakeNotificationCenter()
    let testing = AppEnvironment.withAgentUI(
        configuration: LaunchConfiguration(mode: .uiTest, dataDirectory: directory), notificationCenter: center)
    #expect(testing.agents.status == .off)
    #expect(center.categories.isEmpty && center.delegate == nil)  // no notification setup in tests
    let channel = AppEnvironment.makeNotificationChannel(center)
    withExtendedLifetime(channel) {
        #expect(!center.categories.isEmpty && center.delegate != nil)
    }
}

@MainActor
@Test(
    "a Keychain failure shows why agent access is off and why Regenerate didn't work", .tags(.snapshot), .spec("MCP-13")
)
func agentsSettingsKeychainFailure() async throws {
    let workspace = WorkspaceModel(connections: [], connector: ScriptedDatabaseConnector())
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    let host = AgentsHost(
        workspace: workspace, auditStore: store, keychain: FailingKeychainClient(), defaults: isolatedDefaults(),
        presenter: DenyAllPresenter())
    host.preferences.isEnabled = true
    await host.apply()
    host.regenerateToken()
    #expect(host.tokenProblem != nil)
    guard case .failed(let problem) = host.status else {
        Issue.record("expected a failure")
        return
    }
    #expect(problem.recoverySuggestion == "Unlock your Mac's login keychain, then try again.")
    snapshot(AgentsSettingsPane(agents: host), "keychainFailed", size: CGSize(width: 620, height: 760))
}

@MainActor
@Test("acknowledgements list every shipped library with its licence text", .tags(.snapshot), .spec("FREE-01"))
func acknowledgements() {
    let entries = Acknowledgement.bundled()
    let names = Set(entries.map(\.name))
    for required in ["libmongoc and libbson", "OpenSSL", "libssh2", "Zstandard", "zlib", "utf8proc", "GRDB.swift"] {
        #expect(names.contains(required), "\(required) is missing")
    }
    #expect(entries.allSatisfy { !$0.text.isEmpty && !$0.license.isEmpty })
    // No purchase service ships (FREE-01).
    #expect(entries.count == 9 && !names.contains("RevenueCat"))
    #expect(entries.first { $0.name == "libssh2" }?.title == "libssh2 1.11.1")
    #expect(Acknowledgement.bundled(in: Bundle(for: SnapshotHostWitness.self)).isEmpty)
    let sample = Acknowledgement(
        name: "Sample", version: "", license: "MIT License", text: "Permission is hereby granted…")
    #expect(sample.title == "Sample")
    // A licence's own 80-column lines fit the text column whole, so they're never broken again mid-line.
    let eighty = String(repeating: "0", count: 80) as NSString
    let lineWidth = eighty.size(withAttributes: [.font: Typography.dataNSFont()]).width
    let scroller = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
    #expect(lineWidth <= AcknowledgementsView.textMinWidth - 2 * Spacing.l - scroller)
    #expect(AcknowledgementsView.defaultSize.width >= AcknowledgementsView.minWidth)
    let size = CGSize(width: AcknowledgementsView.minWidth, height: 420)
    snapshot(AcknowledgementsView(entries: [sample]), "list", size: size)
    snapshot(AcknowledgementsView(entries: []), "missing", size: size)
}

/// A class in the test bundle, which has no acknowledgements resource.
private final class SnapshotHostWitness {}

@MainActor
@Test("Add to File opens the client's documented config file, showing hidden files", .spec("MCP-14"))
func clientSetupPanel() throws {
    let panel = ClientSetupSheet.configurationPanel(suggested: "~/.cursor/mcp.json")
    #expect(panel.canChooseFiles && !panel.canChooseDirectories && panel.showsHiddenFiles)
    // The user's own home, not the sandbox container's.
    let home = try #require(UserHomeDirectory.path)
    #expect(panel.directoryURL?.path == (home as NSString).appendingPathComponent(".cursor"))
    #expect(panel.prompt == "Add Tallhorn")
    #expect(ClientSetupSheet.configurationPanel(suggested: nil).message == "Choose the client's configuration file.")
}

// QA F-M13-5: durations printed as grouped milliseconds ("18.648 ms" for 18.6 seconds).
@Test("Agent Activity writes durations as the status lines do", .spec("MCP-41"))
func activityDurations() {
    #expect(AuditRow.durationText(18_648) == ElapsedTime.format(.milliseconds(18_648)))
    #expect(AuditRow.durationText(18_648).hasSuffix(" s") && AuditRow.durationText(18).hasSuffix(" ms"))
}

// QA F-M13-2: VoiceOver heard "Operation" but not the operation. F-M13-4: a dashboard's file read "Namespace".
@MainActor
@Test(
    "the approval panel reads out what's being allowed, and labels a file as a file", .spec("MCP-21"),
    .timeLimit(.minutes(3)))
func approvalPanelReadsTheOperation() async {
    let request = ConfirmationRequest(
        title: "Allow Claude Code to delete the dashboard “Ops”?", summary: "Moves it to the Trash.",
        detail: "Orders by status\nRevenue", subject: "Ops", subjectLabel: "Dashboard", location: "Ops.dashboard.json",
        locationLabel: "File", coalesces: false, isDestructive: true)
    let model = ApprovalPanelModel(
        request: request, principal: Principal(clientName: "Claude Code", transport: "http"),
        configuration: ApprovalPanelConfiguration(locationLabel: "Namespace")
    ) { _ in }
    let view = await hostView(
        ApprovalPanelView(model: model, icon: NSImage(size: NSSize(width: 48, height: 48))),
        size: CGSize(width: ApprovalPanelView.width, height: 420))
    let elements = hostedElements(in: view)
    #expect(elements.contains { $0.text == "File, Ops.dashboard.json" })
    #expect(!elements.contains { $0.text.hasPrefix("Namespace") })
    #expect(elements.contains { $0.text == "Orders by status\nRevenue" })  // the operation itself, as text
}

@MainActor
@Test("a moved agent port names both ports as plain numbers and where to update clients", .spec("MCP-13"))
func portMoveNotice() {
    let text = AgentsSettingsPane.portMoveDetail(AgentPreferences.PortMove(from: 53725, to: 51289))
    #expect(text.contains("53725") && text.contains("51289"))
    #expect(!text.contains("53,725") && !text.contains("53 725"))
    #expect(text.contains("new token") && text.contains("Connect a Client"))
}
