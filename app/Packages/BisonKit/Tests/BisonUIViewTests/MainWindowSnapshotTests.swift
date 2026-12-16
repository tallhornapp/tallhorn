import BisonAXID
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SnapshotTesting
import SuiteCore
import SuiteDesign
import SuiteKeychain
import SuiteTestSupport
import SwiftUI
import Testing

@testable import BisonUI

private let windowSize = CGSize(width: 1000, height: 620)

private func snapshot(
    _ view: some View, _ name: String, _ appearance: SnapshotAppearance, size: CGSize = windowSize,
    precision: Float = 0.995, testName: String = #function
) {
    // ≤0.5% of pixels may differ: a focused text field's blinking caret otherwise makes runs flaky.
    assertHostedSnapshot(
        of: view, size: size, appearance: appearance, as: .image(precision: precision, perceptualPrecision: 0.98),
        named: "\(name)-\(appearance.rawValue)", testName: testName)
}

private let local = ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017", environment: .development)
private let prod = ConnectionProfile(
    name: "Production", uri: "mongodb+srv://cluster0.abcde.mongodb.net", environment: .production)
private let down = ConnectionProfile(name: "Old Staging", uri: "mongodb://down.example.com:27017")

/// Local connected with qa_shop expanded and selected; Production idle; Old Staging failed.
private func browsingModel() async -> WorkspaceModel {
    let connector = InMemoryDatabaseConnector(failingHosts: ["down.example.com:27017"])
    let model = WorkspaceModel(connections: [local, prod, down], connector: connector)
    await model.setExpanded(true, connection: local.id)
    await model.setExpanded(true, database: "qa_shop", connection: local.id)
    await model.connect(down.id)
    // A database (not a collection) keeps full-window snapshots deterministic: the documents view loads
    // asynchronously and has its own snapshots.
    model.selection = .database(local.id, "qa_shop")
    // Load the overview's statistics up front, so snapshots don't catch them half-loaded.
    await model.overview(of: "qa_shop", connection: local.id)?.load()
    await model.overview(of: local.id)?.load()
    return model
}

@MainActor
@Test(
    "empty workspace invites creating a connection", .tags(.snapshot), .spec("UI-01", "UI-05"),
    arguments: SnapshotAppearance.allCases)
func emptyWorkspace(appearance: SnapshotAppearance) {
    let model = WorkspaceModel(connector: InMemoryDatabaseConnector())
    snapshot(MainWindow(model: model), "empty", appearance)
}

@MainActor
@Test(
    "sidebar shows connections, databases and collections with state", .tags(.snapshot), .spec("UI-01", "UI-02"),
    arguments: SnapshotAppearance.allCases)
func browsing(appearance: SnapshotAppearance) async {
    snapshot(MainWindow(model: await browsingModel()), "browsing", appearance)
}

/// The full-window snapshots can't show the sidebar: on macOS 26 it's a Liquid Glass pane that the
/// window server composites. Snapshot the sidebar content on its own instead.
@MainActor
@Test(
    "sidebar tree: connected, idle and failed connections", .tags(.snapshot), .spec("UI-02"),
    arguments: SnapshotAppearance.allCases)
func sidebarTree(appearance: SnapshotAppearance) async {
    snapshot(SidebarView(model: await browsingModel()), "tree", appearance, size: CGSize(width: 280, height: 420))
}

@MainActor
@Test(
    "sidebar Recents and a collection's section rows", .tags(.snapshot), .spec("UI-02", "UI-03"),
    arguments: SnapshotAppearance.allCases)
func sidebarRecentsAndSections(appearance: SnapshotAppearance) async {
    let model = await browsingModel()
    model.selection = .collection(local.id, database: "qa_shop", name: "users")
    model.selection = .section(local.id, database: "qa_shop", collection: "orders", .aggregation)
    model.expandedCollections.remove(.collection(connection: local.id, database: "qa_shop", collection: "users"))
    snapshot(SidebarView(model: model), "recents", appearance, size: CGSize(width: 280, height: 520))
    #expect(model.recentTabs.map(\.title) == ["orders", "users"])
}

@MainActor
@Test("sidebar filter narrows to matching collections", .tags(.snapshot), .spec("UI-02"))
func sidebarFiltered() async {
    let model = await browsingModel()
    model.filterText = "order"
    snapshot(SidebarView(model: model), "filtered", .light, size: CGSize(width: 280, height: 300))
}

@MainActor
@Test(
    "a failed connection explains the problem in the detail pane", .tags(.snapshot), .spec("UI-02"),
    arguments: SnapshotAppearance.allCases)
func failedConnectionDetail(appearance: SnapshotAppearance) async {
    let model = await browsingModel()
    model.selection = .connection(down.id)
    snapshot(MainWindow(model: model), "failed", appearance)
}

@MainActor
@Test("detail panes for connection, database and no selection", .tags(.snapshot))
func detailPanes() async {
    let model = await browsingModel()
    model.selection = .connection(local.id)
    snapshot(DetailView(model: model), "connection", .light, size: CGSize(width: 600, height: 400))
    model.selection = .database(local.id, "qa_shop")
    snapshot(DetailView(model: model), "database", .light, size: CGSize(width: 600, height: 400))
    model.selection = nil
    snapshot(DetailView(model: model), "noSelection", .light, size: CGSize(width: 600, height: 400))
    model.selection = .connection(prod.id)
    snapshot(DetailView(model: model), "disconnected", .light, size: CGSize(width: 600, height: 400))
}

@MainActor
@Test(
    "connection editor: new, invalid, authentication tab with test results", .tags(.snapshot),
    .spec("CONN-01", "CONN-05"), arguments: SnapshotAppearance.allCases)
func connectionEditorSheet(appearance: SnapshotAppearance) {
    let model = WorkspaceModel(connector: InMemoryDatabaseConnector())
    model.beginNewConnection()
    let size = CGSize(width: 600, height: 620)
    guard let editor = model.editor else { return }
    snapshot(ConnectionEditorSheet(editor: editor, workspace: model), "new", appearance, size: size)
    editor.uriText = "http://nope"
    snapshot(ConnectionEditorSheet(editor: editor, workspace: model), "invalid", appearance, size: size)
    editor.uriText = "mongodb://ann:secret@db.example.com:27017/?authSource=admin&tls=true"
    editor.section = .authentication
    snapshot(ConnectionEditorSheet(editor: editor, workspace: model), "authentication", appearance, size: size)
    editor.edit {
        $0.tlsAllowInvalidCertificates = true
        $0.tlsCAFile = "/Users/me/ca.pem"
    }
    editor.section = .tls
    snapshot(ConnectionEditorSheet(editor: editor, workspace: model), "tls", appearance, size: size)
    editor.edit {
        $0.readPreference = .secondaryPreferred
        $0.connectTimeoutMS = 5000
        $0.directConnection = true
        $0.setOption("retryWrites", "false")
    }
    editor.section = .advanced
    snapshot(ConnectionEditorSheet(editor: editor, workspace: model), "advanced", appearance, size: size)
}

@MainActor
@Test("test results show passed, failed and skipped steps", .tags(.snapshot), .spec("CONN-05"))
func connectionTestRows() {
    let steps = [
        ConnectionTestStep(.resolve, .passed("3 hosts"), duration: .milliseconds(12)),
        ConnectionTestStep(
            .connect,
            .failed(
                Problem(
                    title: "Can't reach cluster0.example.mongodb.net", message: "No server responded in time.",
                    recoverySuggestion: "In Atlas, add your current IP address under Network Access, then try again.",
                    details: "No suitable servers found")), duration: .seconds(10)),
        ConnectionTestStep(.authenticate, .skipped("Not reached")),
        ConnectionTestStep(.server, .running),
    ]
    snapshot(
        VStack(alignment: .leading) { ForEach(steps) { ConnectionTestRow(step: $0) } }.padding(),
        "steps", .light, size: CGSize(width: 520, height: 200))
}

@MainActor
@Test("the general settings pane", .tags(.snapshot), arguments: SnapshotAppearance.allCases)
func generalSettings(appearance: SnapshotAppearance) {
    snapshot(GeneralSettingsPane(), "settingsGeneral", appearance, size: CGSize(width: 520, height: 400))
    snapshot(PrivacySettingsPane(), "settingsPrivacy", appearance, size: CGSize(width: 520, height: 320))
}

/// At the size Settings gives it. Nothing blinks here, so as few pixels may differ as in a strip: a word of the
/// explanation is more than 54.
@MainActor
@Test(
    "the general settings pane with its Updates section", .tags(.snapshot), .spec("UPD-02"), .timeLimit(.minutes(3)),
    arguments: SnapshotAppearance.allCases)
func generalSettingsWithUpdates(appearance: SnapshotAppearance) throws {
    let preferences = InMemoryDefaults()  // only read: the pane's own defaults show
    snapshot(
        GeneralSettingsPane(updates: try askingModel()).defaultAppStorage(preferences), "settingsGeneral", appearance,
        size: CGSize(width: SettingsLayout.sheetWidth, height: SettingsLayout.generalHeight(showsUpdates: true)),
        precision: 0.9998)
}

@MainActor
@Test("helpers: kinds have symbols and help, environments map, titles are localized")
func helpers() {
    #expect(CollectionInfo.Kind.view.symbolName == "eye")
    #expect(Set(CollectionSection.allCases.map(\.symbolName)).count == CollectionSection.allCases.count)
    #expect(CollectionInfo.Kind.timeseries.help(name: "m").contains("time series"))
    #expect(CollectionInfo.Kind.collection.help(name: "c") == "c")
    for env in ConnectionEnvironment.allCases {
        #expect(!env.title.isEmpty)
        _ = DeploymentEnvironment(env)
    }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bison-scenes-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let env = AppEnvironment.live(configuration: .init(mode: .uiTest, dataDirectory: dir))
    _ = BisonScenes(environment: env).body
    #expect(SceneID.main == "main")
}

@MainActor
@Test(
    "sidebar transient and edge states: connecting, empty server, empty database, failures", .tags(.snapshot),
    .spec("UI-02"))
func sidebarStates() async throws {
    let connecting = ConnectionProfile(name: "Connecting", uri: "mongodb://slow:1")
    let emptyServer = ConnectionProfile(name: "Empty Server", uri: "mongodb://empty:1")
    let connector = ScriptedDatabaseConnector(catalog: [:])
    let model = WorkspaceModel(connections: [emptyServer, connecting], connector: connector)
    await model.setExpanded(true, connection: emptyServer.id)  // connected, no databases

    connector.holdNextConnect()
    let pending = Task { await model.setExpanded(true, connection: connecting.id) }
    try await waitWhile { !connector.isHoldingConnect }
    snapshot(SidebarView(model: model), "connecting", .light, size: CGSize(width: 280, height: 240))
    connector.releaseConnect()
    await pending.value

    // A database with no collections, and one whose listing failed.
    connector.setCatalog(["empty_db": [], "locked_db": []])
    await model.refresh(emptyServer.id)
    await model.setExpanded(true, database: "empty_db", connection: emptyServer.id)
    connector.failListCollections(with: Problem(title: "Not authorized", message: "listCollections denied"))
    await model.setExpanded(true, database: "locked_db", connection: emptyServer.id)
    snapshot(SidebarView(model: model), "emptyAndFailed", .light, size: CGSize(width: 280, height: 300))
}

@MainActor
@Test("an expanded connection that failed shows the error with Retry", .tags(.snapshot), .spec("UI-02"))
func sidebarFailedExpanded() async {
    let model = await browsingModel()
    await model.setExpanded(true, connection: down.id)
    snapshot(SidebarView(model: model), "failedExpanded", .light, size: CGSize(width: 280, height: 480))
}

@MainActor
@Test("detail while connecting, and a collection whose connection isn't open", .tags(.snapshot), .spec("UI-02"))
func connectingAndNotConnectedDetail() async throws {
    let connector = ScriptedDatabaseConnector()
    let model = WorkspaceModel(connections: [local], connector: connector)
    model.selection = .collection(local.id, database: "qa_shop", name: "orders")
    snapshot(DetailView(model: model), "collectionNotConnected", .light, size: CGSize(width: 600, height: 400))

    connector.holdNextConnect()
    model.now = { .distantFuture }  // no elapsed time yet, however long the test took to get here
    let pending = Task { await model.connect(local.id) }
    try await waitWhile { !connector.isHoldingConnect }
    model.selection = .connection(local.id)
    snapshot(DetailView(model: model), "connecting", .light, size: CGSize(width: 600, height: 400))
    connector.releaseConnect()
    await pending.value
}

@MainActor
@Test("problems show as a dismissible banner, not an alert", .tags(.snapshot), arguments: SnapshotAppearance.allCases)
func problemBanner(appearance: SnapshotAppearance) {
    var dismissed = false
    let banner = ProblemBanner(
        problem: Problem(
            title: "Saved connections couldn't be opened", message: "Connections you add now won't be saved.",
            recoverySuggestion: "Check disk space and permissions."),
        dismiss: { dismissed = true })
    snapshot(banner, "banner", appearance, size: CGSize(width: 640, height: 70))
    banner.dismiss()
    #expect(dismissed)
}

/// The strips on their own, at the detail column's narrowest. In a picture of the whole window a wrong symbol or word
/// is fewer pixels than may differ; here, with no caret to blink, 8 may (11 in the question's, which is taller). Where
/// the strip sits in the window is checked in `UpdateBannerTests`.
///
/// The question is drawn as in the window in front: only there does its main button, Check Daily, look like one. The
/// spinner of Checking… stands still in a window that's never shown.
@MainActor
@Test(
    "the question, Checking… and each answer to Check for Updates… is a strip with its symbol, text and buttons",
    .tags(.snapshot), .spec("UPD-01", "UPD-02"), .timeLimit(.minutes(3)), arguments: UpdateStripCase.allCases,
    SnapshotAppearance.allCases)
func updateStrip(strip: UpdateStripCase, appearance: SnapshotAppearance) async throws {
    let updates = try await strip.shown()
    snapshot(
        UpdateBanner(updates: updates).frame(maxHeight: .infinity, alignment: .top)
            .environment(\.appearsActive, strip == .updateQuestion), strip.rawValue, appearance,
        size: CGSize(width: MainWindowLayout.detailMinWidth, height: strip == .updateQuestion ? 80 : 60),
        precision: 0.9998)
}

@MainActor
private func expectQuestion(in language: String) async throws {
    // Under Xcode the snapshot library attaches a picture it records, or one that doesn't match, to the XCTest case
    // that's running. This process has none, and XCTest would trap before the mismatch is checked again or reported.
    unsetenv("__XCODE_BUILT_PRODUCTS_DIR_PATHS")
    try setUpMac(languages: [language])
    try Translation(language).show()
    let updates = try await UpdateStripCase.updateQuestion.shown()
    for appearance in SnapshotAppearance.allCases {
        snapshot(
            UpdateBanner(updates: updates).frame(maxHeight: .infinity, alignment: .top)
                .environment(\.appearsActive, true), language, appearance,
            size: CGSize(width: MainWindowLayout.detailMinWidth, height: 80), precision: 0.9998,
            testName: "translatedQuestion(language:)")
    }
}

/// What the measurements in `WindowFitTests` can't tell: that no mark above or below a letter is cut off, and that a
/// strip read from right to left has its symbol on the right and the names in its text where they belong.
@Test(
    "the question in Vietnamese, its tallest translation, and in Arabic, from right to left", .tags(.snapshot),
    .spec("UPD-02"), .timeLimit(.minutes(3)), arguments: ["vi", "ar"])
nonisolated func translatedQuestion(language: String) async {
    await #expect(processExitsWith: .success) { [language = language as String] in
        try await expectQuestion(in: language)
    }
}

@MainActor
@Test("Test Connection lists each step under an identifier the UI tests find", .spec("CONN-05"))
func connectionTestResultsIdentifiers() async throws {
    let model = WorkspaceModel(connector: InMemoryDatabaseConnector())
    model.beginNewConnection()
    let editor = try #require(model.editor)
    editor.uriText = "mongodb://localhost:27017"
    await model.testEditorConnection()
    #expect(!editor.testSteps.isEmpty && !editor.testSteps.contains(where: \.isFailure))
    _ = snapshotHost(ConnectionTestResults(editor: editor), size: CGSize(width: 520, height: 200), appearance: .light)
    #expect(AXID.NewConnection.testStep(ConnectionTestStep.Kind.connect.rawValue) == "newConnection.testStep.connect")
}

@MainActor
@Test(
    "a connection's context menu offers what its state allows", .tags(.snapshot), .spec("UI-02"),
    arguments: ["connected", "connecting", "idle", "failed"])
func connectionContextMenu(state: String) async throws {
    let model = await browsingModel()
    let node: ConnectionNode
    switch state {
    case "connected": node = try #require(model.node(local.id))
    case "failed": node = try #require(model.node(down.id))
    case "connecting":
        var connecting = try #require(model.node(prod.id))
        connecting.state = .connecting
        node = connecting
    default: node = try #require(model.node(prod.id))
    }
    snapshot(
        VStack(alignment: .leading) { ConnectionMenu(node: node, model: model) }.padding(), "menu-\(state)", .light,
        size: CGSize(width: 220, height: 200))
}

@MainActor
@Test(
    "sidebar: read-only lock, a disconnected expanded connection, and a database still loading", .tags(.snapshot),
    .spec("UI-02", "CONN-17"))
func sidebarReadOnlyAndLoading() async {
    let locked = ConnectionProfile(name: "Reporting", uri: "mongodb://reports:27017", isReadOnly: true)
    let model = WorkspaceModel(connections: [local, locked], connector: ScriptedDatabaseConnector())
    await model.setExpanded(true, connection: local.id)
    await model.setExpanded(true, connection: locked.id)
    // Expanded, but its collections haven't been listed yet.
    model.expandedDatabases.insert(WorkspaceModel.DatabaseKey(locked.id, "qa_shop"))
    await model.disconnect(local.id)
    // Disconnecting collapses the row; a restored expansion of a closed connection shows no children.
    model.expandedConnections.insert(local.id)
    #expect(model.node(local.id)?.state == .disconnected)
    #expect(model.node(locked.id)?.profile.isReadOnly == true)
    snapshot(SidebarView(model: model), "readOnlyLoading", .light, size: CGSize(width: 280, height: 300))
}

@MainActor
@Test(
    "the main window presents the editor, link prefill and delete confirmation, and shows load problems",
    .spec("UI-01", "MCP-15"))
func mainWindowPresentations() async throws {
    let model = await browsingModel()
    let agents = AgentsHost(
        workspace: model, auditStore: nil, keychain: InMemoryKeychainClient(),
        defaults: UserDefaults(suiteName: "bison.tests.\(UUID().uuidString)") ?? .standard,
        presenter: DenyAllPresenter())
    let size = CGSize(width: 1000, height: 620)

    // SwiftUI doesn't attach sheets or dialogs offscreen; this builds their content. The sheets have their own
    // snapshots.
    model.beginNewConnection()
    _ = snapshotHost(MainWindow(model: model, agents: agents), size: size, appearance: .light)
    #expect(model.editor != nil)
    model.cancelEditor()

    let namespace = try BisonNamespace(connectionID: local.id, database: "qa_shop", collection: "orders")
    model.pendingLink = PendingLink(
        link: .prefillQuery(try QueryPrefill(namespace: namespace, draft: QueryDraft(filter: "{ status: 'paid' }"))),
        destination: "Local · qa_shop.orders", text: "filter: { status: 'paid' }", mentionsServerSideJavaScript: false)
    _ = snapshotHost(MainWindow(model: model, agents: agents), size: size, appearance: .light)
    model.cancelPendingLink()
    #expect(model.pendingLink == nil)

    model.requestDelete(down.id)
    _ = snapshotHost(MainWindow(model: model, agents: agents), size: size, appearance: .light)
    #expect(model.pendingDeletion == down.id)
    model.cancelDelete()

    model.problem = Problem(
        title: "Saved connections couldn't be opened", message: "Connections you add now won't be saved.")
    // The banner itself is snapshotted in problemBanner(); offscreen, the window's top inset clips it.
    _ = snapshotHost(MainWindow(model: model, agents: agents), size: size, appearance: .light)
    #expect(model.problem != nil)
}

@MainActor
@Test("selecting a collection on a connected connection shows its documents in the detail pane", .spec("UI-02"))
func collectionDetailShowsDocuments() async throws {
    let model = await browsingModel()
    model.selection = .collection(local.id, database: "qa_shop", name: "orders")
    let tab = try #require(model.activeTab)
    let documents = try #require(model.documents(for: tab))
    #expect(documents.page.value == nil)
    // Showing the pane starts the first page.
    _ = snapshotHost(MainWindow(model: model), size: windowSize, appearance: .light)
    for _ in 0..<500 where documents.page.value == nil { await Task.yield() }
    #expect(documents.page.value?.documents.isEmpty == false)
}
