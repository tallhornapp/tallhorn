import AppKit
import BisonAXID
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import MCPAudit
import SuiteCore
import SuiteDesign
import SuiteKeychain
import SuiteStorage
import SuiteTestSupport
import SwiftUI
import Testing

@testable import BisonUI

// App Review Guideline 4 covers text cut off the screen. These check that screens and sheets fit the
// windows that hold them, at the sizes those windows allow.

/// The narrowest a view lays out: proposed almost no width, it takes what its controls can't give up.
@MainActor
private func narrowestWidth(_ view: some View) -> CGFloat {
    NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 1, height: 2_000)).width
}

@MainActor
private func agentsHost() throws -> AgentsHost {
    let workspace = WorkspaceModel(connections: [], connector: ScriptedDatabaseConnector())
    let name = "bison.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name) ?? .standard
    defaults.removePersistentDomain(forName: name)
    return AgentsHost(
        workspace: workspace,
        auditStore: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)),
        keychain: InMemoryKeychainClient(), defaults: defaults, presenter: DenyAllPresenter())
}

@MainActor
@Test("the window's minimum is its two columns' minimums, and it opens with both at their ideal widths", .spec("UI-01"))
func mainWindowLayout() {
    #expect(MainWindowLayout.minWidth == MainWindowLayout.sidebarMinWidth + MainWindowLayout.detailMinWidth)
    #expect(
        MainWindowLayout.defaultSize.width == MainWindowLayout.sidebarIdealWidth + MainWindowLayout.detailIdealWidth)
    #expect(MainWindowLayout.defaultSize.width > MainWindowLayout.minWidth)
    #expect(MainWindowLayout.defaultSize.height > MainWindowLayout.minHeight)
}

@MainActor
@Test(
    "the Documents screen at its widest (options, JSON, agents) fits the detail column's minimum",
    .spec("UI-01", "QRY-01"), .timeLimit(.minutes(3)))
func documentsFitTheDetailColumn() async throws {
    let client = try await ScriptedDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(
        namespace: MongoNamespace(database: "qa_shop", collection: "orders"), client: client, clock: TestClock())
    await model.reload()
    model.draft.projection = "{ status: 1 }"  // the options rows show
    model.viewMode = .json  // adds Canonical to the status bar
    let view = DocumentsView(model: model).environment(try agentsHost())
    let narrowest = narrowestWidth(view)
    #expect(narrowest > 400)  // it measured the controls, not an empty view
    #expect(narrowest <= MainWindowLayout.detailMinWidth, "Documents needs \(narrowest) pt")
}

@MainActor
@Test(
    "Aggregation, Indexes and the Query Builder fit the detail column's minimum", .spec("UI-01", "AGG-01", "QRY-09"),
    .timeLimit(.minutes(3)))
func otherScreensFitTheDetailColumn() async throws {
    let orders = MongoNamespace(database: "qa_shop", collection: "orders")
    let client = try await ScriptedDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let agents = try agentsHost()
    let aggregation = AggregationModel(namespace: orders, client: client, clock: TestClock())
    let indexes = IndexesModel(namespace: orders, client: client)
    await indexes.refresh()
    let local = ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017")
    let workspace = WorkspaceModel(connections: [local], connector: InMemoryDatabaseConnector())
    let builder = QueryBuilderModel(
        workspace: workspace, store: InMemorySavedQueries(), clock: TestClock(), abandonedRuns: { 0 })
    builder.target = QueryBuilderModel.Target(connectionID: local.id, database: "qa_shop", collection: "orders")
    await builder.loadTargetLists()
    builder.text = "db.orders.find({ status: 'paid' })"
    let widths = [
        ("Aggregation", narrowestWidth(AggregationView(model: aggregation).environment(agents))),
        ("Indexes", narrowestWidth(IndexesView(model: indexes))),
        ("Query Builder", narrowestWidth(QueryBuilderView(model: builder).environment(agents))),
    ]
    for (screen, width) in widths {
        // Above 50 pt: it measured the screen's controls (Indexes gives way the most: its table scrolls sideways).
        #expect(width > 50 && width <= MainWindowLayout.detailMinWidth, "\(screen) needs \(width) pt")
    }
}

@MainActor
@Test(
    "a dashboard, viewed and edited, fits the detail column's minimum", .spec("UI-01", "FREE-01", "DSH-06"),
    .timeLimit(.minutes(3)))
func dashboardFitsTheDetailColumn() async throws {
    let local = ConnectionProfile(name: "Sample", uri: "mongodb://sample")
    let workspace = WorkspaceModel(connections: [local], connector: ScriptedDatabaseConnector())
    let store = InMemoryDashboards()
    let widgets = (0..<4).map { index in
        DashboardWidget(
            id: "w\(index)", title: "Orders waiting for a refund \(index)", kind: .metric(MetricSpec()),
            source: DataSource(connection: "Sample", database: "qa_shop", query: "db.orders.countDocuments({})"),
            width: 1)
    }
    let dashboard = Dashboard(title: "Orders and refunds by country, this quarter", widgets: widgets)
    try await store.save(dashboard, id: "ops")
    let model = DashboardModel(
        id: "ops", dashboard: dashboard, workspace: workspace, library: DashboardLibrary(store: store),
        clock: TestClock())
    await model.runAndWait()
    let agents = try agentsHost()
    let size = CGSize(width: MainWindowLayout.detailMinWidth, height: MainWindowLayout.minHeight)
    for editing in [false, true] {
        model.isEditing = editing
        let view = DashboardView(model: model, workspace: workspace).environment(agents)
        let narrowest = narrowestWidth(view)
        #expect(
            narrowest > 50 && narrowest <= MainWindowLayout.detailMinWidth, "editing \(editing) needs \(narrowest) pt")
        let problems = controlsThatDontFit(in: await hostView(view, size: size))
        #expect(problems.isEmpty, "editing \(editing): \(problems.joined(separator: "; "))")
    }
}

@MainActor
@Test("Settings ▸ Agents' sheets fit inside the Settings window", .spec("MCP-01", "MCP-14"))
func settingsSheetsFit() {
    #expect(ClientSetupSheet.size.height <= SettingsLayout.agentsHeight)
    let consent = NSHostingController(rootView: AgentsConsentSheet(allow: {}, cancel: {})).sizeThatFits(
        in: CGSize(width: SettingsLayout.sheetWidth, height: 2_000))
    #expect(consent.width <= SettingsLayout.sheetWidth)
    #expect(consent.height <= SettingsLayout.agentsHeight)
}

@MainActor
@Test(
    "Test Connection's results hug a short list and scroll past their cap; the sheet fits the window", .spec("CONN-05"),
    .timeLimit(.minutes(3)))
func connectionTestResultsAreCapped() async throws {
    let passing = WorkspaceModel(connector: InMemoryDatabaseConnector())
    passing.beginNewConnection()
    let editor = try #require(passing.editor)
    editor.uriText = "mongodb://localhost:27017"
    await passing.testEditorConnection()
    let short = NSHostingController(rootView: ConnectionTestResults(editor: editor).frame(width: 552))
        .sizeThatFits(in: CGSize(width: 552, height: 2_000))
    #expect(short.height > 0 && short.height < ConnectionEditorSheet.testResultsMaxHeight)

    let failing = ScriptedDatabaseConnector()
    failing.failConnect(
        with: Problem(
            title: "Can't reach 10.255.255.1:27017",
            message: "No suitable servers found.",
            // Long enough to run past the cap with Details folded.
            recoverySuggestion: String(
                repeating: "Check the host name, that the server is running and that your network allows it. ",
                count: 12),
            details: "No suitable servers found"))
    let failed = WorkspaceModel(connector: failing)
    failed.beginNewConnection()
    let failedEditor = try #require(failed.editor)
    failedEditor.uriText = "mongodb://10.255.255.1:27017"
    await failed.testEditorConnection()
    #expect(failedEditor.testSteps.contains { $0.isFailure })
    let long = NSHostingController(rootView: ConnectionTestResults(editor: failedEditor).frame(width: 552))
        .sizeThatFits(in: CGSize(width: 552, height: 2_000))
    #expect(long.height == ConnectionEditorSheet.testResultsMaxHeight)
    // The whole sheet, with those results, fits the main window at its minimum height.
    let sheet = NSHostingController(rootView: ConnectionEditorSheet(editor: failedEditor, workspace: failed))
        .sizeThatFits(in: CGSize(width: 600, height: 2_000))
    #expect(sheet.height <= MainWindowLayout.minHeight, "the sheet is \(sheet.height) pt tall")
}

/// Every view under `view`, depth first.
@MainActor
private func descendants(of view: NSView) -> [NSView] {
    view.subviews.flatMap { [$0] + descendants(of: $0) }
}

@MainActor
@Test(
    "the sidebar's filter sits under its list, so no row scrolls behind the field", .spec("UI-02"),
    .timeLimit(.minutes(3)))
func sidebarFilterBelowTheList() async throws {
    let connections = (0..<30).map { ConnectionProfile(name: "Connection \($0)", uri: "mongodb://h\($0)") }
    let model = WorkspaceModel(connections: connections, connector: ScriptedDatabaseConnector())
    let host = await hostView(SidebarView(model: model), size: CGSize(width: 260, height: 400))
    let views = descendants(of: host)
    let list = try #require(views.compactMap { $0 as? NSOutlineView }.first?.enclosingScrollView)
    // The sidebar's only editable text field.
    let filter = try #require(views.first { ($0 as? NSTextField)?.isEditable == true })
    let listFrame = list.convert(list.bounds, to: nil)
    let filterFrame = filter.convert(filter.bounds, to: nil)
    // Window coordinates grow upward: the list ends above the field's top.
    #expect(listFrame.minY >= filterFrame.maxY)
    #expect(list.documentView.map { $0.frame.height > list.contentSize.height } == true)  // the rows do scroll
}

@MainActor
@Test(
    "a row selected from elsewhere scrolls into view, above the filter", .spec("UI-02"), .timeLimit(.minutes(3)))
func sidebarRevealsTheSelection() async throws {
    let connections = (0..<30).map { ConnectionProfile(name: "Connection \($0)", uri: "mongodb://h\($0)") }
    let model = WorkspaceModel(connections: connections, connector: ScriptedDatabaseConnector())
    let host = await hostView(SidebarView(model: model), size: CGSize(width: 260, height: 400))
    let outline = try #require(descendants(of: host).compactMap { $0 as? NSOutlineView }.first)
    let last = try #require(connections.last)
    #expect(!outline.rows(in: outline.visibleRect).contains(outline.numberOfRows - 1))  // starts off screen

    model.selection = .connection(last.id)
    await settle(host)
    await settle(host)
    #expect(outline.selectedRow >= 0)
    #expect(outline.rows(in: outline.visibleRect).contains(outline.selectedRow))
}

/// The AppKit controls in `host` that lay out narrower than their natural width, or past the host's sides. A macOS
/// that won't squeeze a control below its natural width widens its container instead: the 1.1 New Connection
/// sheet's six equal segments wanted 654 pt of its 560, App Review's macOS kept them at that, and the whole sheet
/// ran off both its edges (Guideline 4). macOS 26.5 squeezed them, so only their natural width shows the problem here.
@MainActor
func controlsThatDontFit(in host: NSView) -> [String] {
    descendants(of: host).compactMap { view -> String? in
        guard let control = view as? NSControl, !control.isHiddenOrHasHiddenAncestor else { return nil }
        // A wrapping label's natural width is its text on one line: narrower, it wraps as meant.
        if let label = control as? NSTextField, label.cell?.wraps == true, label.maximumNumberOfLines != 1 {
            return nil
        }
        let frame = control.convert(control.bounds, to: host)
        let natural = control.intrinsicContentSize.width
        let squeezed = natural != NSView.noIntrinsicMetric && natural > frame.width + 1
        let outside = frame.minX < -1 || frame.maxX > host.bounds.width + 1
        guard squeezed || outside else { return nil }
        let segments = (control as? NSSegmentedControl).map {
            (0..<$0.segmentCount).compactMap($0.label(forSegment:)).joined(separator: "|")
        }
        let name = control.accessibilityLabel() ?? segments ?? ""
        return "\(type(of: control)) “\(name)” needs \(natural) pt, has \(frame.minX)…\(frame.maxX)"
    }
}

@MainActor
@Test(
    "every section of New Connection fits its sheet without squeezing a control", .spec("CONN-01"),
    .timeLimit(.minutes(3)))
func connectionEditorControlsFit() async throws {
    let workspace = WorkspaceModel(connector: InMemoryDatabaseConnector(), fileAccess: FakeConnectionFileAccess())
    workspace.beginNewConnection()
    let editor = try #require(workspace.editor)
    editor.uriText = "mongodb://localhost:27017"
    for section in ConnectionEditorModel.Section.allCases {
        editor.section = section
        let host = await hostView(
            ConnectionEditorSheet(editor: editor, workspace: workspace), size: CGSize(width: 600, height: 640))
        let problems = controlsThatDontFit(in: host)
        #expect(problems.isEmpty, "\(section): \(problems.joined(separator: "; "))")
    }
}

@MainActor
@Test(
    "Settings' panes and the sheets Agents shows fit at their real sizes without squeezing a control",
    .spec("MCP-01", "MCP-14"), .timeLimit(.minutes(3)))
func settingsControlsFit() async throws {
    // A pane's width inside the Settings window's scene padding, the same as its widest sheet.
    let width = SettingsLayout.sheetWidth
    let model = ClientSetupModel(
        serverURL: URL(string: "http://127.0.0.1:4100/mcp"), token: "abcDEF123-_abcDEF123-_abcDEF123")
    let views: [(String, AnyView, CGSize)] = [
        ("General", AnyView(GeneralSettingsPane()), CGSize(width: width, height: SettingsLayout.generalHeight)),
        (
            "Agents", AnyView(AgentsSettingsPane(agents: try agentsHost())),
            CGSize(width: width, height: SettingsLayout.agentsHeight)
        ),
        ("Privacy", AnyView(PrivacySettingsPane()), CGSize(width: width, height: SettingsLayout.privacyHeight)),
        ("Connect a Client", AnyView(ClientSetupSheet(model: model)), ClientSetupSheet.size),
        (
            "Consent", AnyView(AgentsConsentSheet(allow: {}, cancel: {})),
            CGSize(width: width, height: SettingsLayout.agentsHeight)
        ),
    ]
    for (name, view, size) in views {
        let host = await hostView(view, size: size)
        let problems = controlsThatDontFit(in: host)
        #expect(problems.isEmpty, "\(name): \(problems.joined(separator: "; "))")
    }
}

/// The height `text` needs in lines of this width.
private func height(of text: String, in width: CGFloat, style: NSFont.TextStyle) -> CGFloat {
    (text as NSString).boundingRect(
        with: CGSize(width: width, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin,
        attributes: [.font: NSFont.preferredFont(forTextStyle: style)]
    ).height.rounded(.down)
}

/// General with its Updates section, as high as Settings makes it, and what scrolls in it.
@MainActor
private func generalWithUpdates(width: CGFloat) async throws -> (host: NSView, form: NSScrollView) {
    let preferences = InMemoryDefaults()  // only read: the pane's own defaults show
    let host = await hostView(
        GeneralSettingsPane(updates: try askingModel()).defaultAppStorage(preferences),
        size: CGSize(width: width, height: SettingsLayout.generalHeight(showsUpdates: true)))
    return (host, try #require(descendants(of: host).compactMap { $0 as? NSScrollView }.first))
}

// The translations themselves are measured in `generalFitsInEveryLanguage`; this leaves room for a later, longer one.
// A text 1.4 times as long breaks into as many lines as this one does in lines 1.4 times shorter, so the pane stands in
// for that by being narrower.
@MainActor
@Test(
    "General with its Updates section shows all of it without scrolling, also with an explanation 40% longer",
    .spec("UPD-02"), .timeLimit(.minutes(3)), arguments: [1, 1.4])
func generalWithUpdatesFits(length: CGFloat) async throws {
    let explanation = UpdateStripCase.updateQuestion.texts[1]
    func text(_ text: String, in host: NSView) throws -> CGRect {
        try #require(
            hostedElements(in: host).first { $0.text == text && $0.role == NSAccessibility.Role.staticText.rawValue }
        ).frame
    }
    let full = SettingsLayout.sheetWidth
    let (real, _) = try await generalWithUpdates(width: full)
    let english = try text(explanation, in: real)
    let line = full - 2 * english.minX  // from the section's edge to its other edge
    let (host, form) = try await generalWithUpdates(width: line / length + 2 * english.minX)

    let found = try text(explanation, in: host)
    let needed = height(of: explanation, in: line / length, style: .subheadline)
    #expect(needed > 14, "the explanation is longer than a line")
    #expect(found.height >= needed, "the explanation has \(found.height) pt and needs \(needed)")
    if length > 1 { #expect(found.height > english.height) }
    let title = try text("Check for new versions once a day", in: host)
    #expect(
        title.width
            >= ("Check for new versions once a day" as NSString).size(withAttributes: [
                .font: NSFont.preferredFont(forTextStyle: .body)
            ]).width.rounded(.down))
    // All of it is in view, down to its last line.
    let content = try #require(form.documentView).frame.height
    #expect(content <= form.contentSize.height, "\(content) pt of General in \(form.contentSize.height)")
    #expect(found.maxY <= host.bounds.height)
    let problems = controlsThatDontFit(in: host)
    #expect(problems.isEmpty, "\(problems.joined(separator: "; "))")
}

@MainActor
@Test(
    "the Settings window makes room for the Updates section, and stays as it was without one",
    .spec("UPD-02", "UPD-03"), .timeLimit(.minutes(3)))
func settingsWindowHeight() async throws {
    func general(_ updates: UpdatesModel?) async throws -> NSScrollView {
        let host = await hostView(
            SettingsRoot(updates: updates).defaultAppStorage(InMemoryDefaults()),
            size: CGSize(width: SettingsLayout.width, height: 700))
        return try #require(descendants(of: host).compactMap { $0 as? NSScrollView }.first)
    }
    #expect(try await general(nil).frame.height == 330)  // a build from source, as before the section
    let form = try await general(try askingModel())
    #expect(form.frame.height == SettingsLayout.generalHeight(showsUpdates: true))
    let content = try #require(form.documentView)
    #expect(content.frame.height <= form.contentSize.height)
}

// MARK: - The update notice in every language

// AC17 of the spec of UPD-01…03. Which translation is the longest depends on the strip, on how its
// buttons press it together and on the script, so all 36 are measured, each with its own texts (`TranslatedViews`).

/// The Macs they're measured on, by their languages. A process reads in one direction, so Arabic and Hebrew get a Mac
/// of their own. Both have Hindi second: macOS then gives every line of text more height, whatever the language it's in
/// (19 pt instead of 16 for a title), and what fits with those lines fits with the usual ones.
private nonisolated let translatedMacs = [["en", "hi"], ["ar", "hi"]]

/// The size of a view with nothing around it, in lines of this width if it's text.
@MainActor
private func naturalSize(_ view: some View, width: CGFloat = 5_000) -> CGSize {
    NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: 5_000))
}

/// What VoiceOver finds in `host`, for checks that are the same in both reading directions: frames are as in a window
/// that reads from left to right. Each check adds what it finds wrong to `problems`.
@MainActor
private struct TranslatedView {
    let elements: [(element: HostedElement, frame: CGRect)]
    private(set) var problems: [String] = []

    init(_ host: NSView, isRightToLeft: Bool) {
        elements = hostedElements(in: host, spokenOnly: true).map { element in
            var frame = element.frame
            if isRightToLeft { frame.origin.x = host.bounds.width - frame.maxX }
            return (element, frame)
        }
    }

    mutating func check(_ isRight: Bool, _ problem: @autoclosure () -> String) {
        if !isRight { problems.append(problem()) }
    }

    /// Checks that VoiceOver finds this element and calls it `label`, if it needs a name. Returns where it is.
    mutating func frame(_ identifier: String, named label: String? = nil) -> CGRect {
        let found = elements.first { $0.element.identifier == identifier }
        check(found != nil, "no \(identifier)")
        let name = found?.element.label ?? ""
        check(label == nil || name == label, "\(identifier) is “\(name)”, not “\(label ?? "")”")
        return found?.frame ?? .null
    }

    /// Checks that a text has the height that all of it needs in lines as wide as it's drawn, and that it stops before
    /// `end`. Returns where it is.
    mutating func text(_ text: String, _ font: Font?, until end: CGFloat) -> CGRect {
        let roles = [NSAccessibility.Role.staticText.rawValue, "AXHeading"]
        guard let frame = elements.first(where: { $0.element.text == text && roles.contains($0.element.role) })?.frame
        else {
            check(false, "nowhere says “\(text)”")
            return .null
        }
        let needed = naturalSize(Text(text).font(font).controlSize(.small), width: frame.width + 1).height
        check(needed > 10 && frame.height > needed - 1, "“\(text)” needs \(needed) pt and has \(frame.height)")
        check(frame.maxX <= end, "“\(text)” ends at \(frame.maxX), past \(end)")
        return frame
    }

    /// Checks that a small button is as large as its label needs it, on one line. Returns where it is. The strip's
    /// buttons aren't AppKit controls, so `controlsThatDontFit` doesn't see them.
    mutating func button(_ label: String, _ identifier: String) -> CGRect {
        let frame = frame(identifier, named: label)
        let natural = naturalSize(Button(label) {}.controlSize(.small))
        check(
            frame.width > natural.width - 1 && abs(frame.height - natural.height) < 1,
            "“\(label)” needs \(natural) and has \(frame.size)")
        return frame
    }
}

@Observable
private final class ShownStrip {
    var updates: UpdatesModel?
}

/// A view in which one update strip after another shows: a window takes far longer to open than to change.
private struct StripByStrip<Content: View>: View {
    let shown: ShownStrip
    @ViewBuilder let content: (UpdatesModel?) -> Content

    var body: some View { content(shown.updates) }
}

@MainActor
private func expectStripsToFit(onMac languages: [String]) async throws {
    try setUpMac(languages: languages)
    let size = CGSize(width: MainWindowLayout.minWidth, height: MainWindowLayout.minHeight)
    try #require(size == CGSize(width: 940, height: 600))
    let workspace = WorkspaceModel(connector: InMemoryDatabaseConnector())
    let agents = try await agentsWithPausedClient(workspace)
    let client = try #require(agents.pausedClient)
    let until = client.until.formatted(date: .omitted, time: .shortened)
    for translation in try Translation.all(readingLike: languages[0]) {
        try translation.show()
        let shown = ShownStrip()
        let window = StripByStrip(shown: shown) { MainWindow(model: workspace, agents: agents, updates: $0) }
        let host = await hostView(window, size: size)
        for strip in UpdateStripCase.allCases {
            shown.updates = try await strip.shown()
            await settle(host)
            var view = TranslatedView(host, isRightToLeft: Translation.readsRightToLeft(languages[0]))

            // The paused-agent strip, at the top of the detail column.
            let paused = view.frame(AXID.Agents.pausedBanner)
            let resume = view.button(try translation.text("agents.letItContinue"), AXID.Agents.resumePaused)
            let message = view.text(
                try translation.text("agents.clientPaused", client.clientName, until), nil,
                until: resume.minX - Spacing.s)
            view.check(
                abs(paused.minY) < 1 && paused.contains(resume) && paused.contains(message), "paused: \(paused)")

            // The update strip right under it: its texts one above the other, then its buttons side by side.
            let banner = view.frame(AXID.Updates.banner)
            view.check(banner.minY >= paused.maxY && banner.minY < paused.maxY + 2, "\(banner) isn't under \(paused)")
            var end = size.width
            for button in try strip.buttons(in: translation).reversed() {
                let frame = view.button(button[1], button[0])
                view.check(banner.contains(frame) && frame.maxX <= end - Spacing.s, "“\(button[1])” is at \(frame)")
                end = frame.minX
            }
            var top = banner.minY
            for (index, text) in try strip.texts(in: translation).enumerated() {
                let font: Font? = index > 0 ? nil : strip == .updateChecking ? .body : .headline
                let frame = view.text(text, font, until: end - Spacing.s)
                view.check(banner.contains(frame) && frame.minY >= top, "“\(text)” is at \(frame) in \(banner)")
                view.check(frame.minX >= MainWindowLayout.sidebarMinWidth, "“\(text)” starts at \(frame.minX)")
                top = frame.maxY
            }

            // The rest of the window is still there. A window whose minimum had grown would push out its top and bottom.
            let screen = view.frame(AXID.Main.emptyState)
            view.check(screen.minY >= banner.maxY && screen.maxY <= size.height, "the screen is at \(screen)")
            let filter = view.frame(AXID.Sidebar.filter)
            view.check(filter.minY > size.height - 60 && filter.maxY <= size.height, "the filter is at \(filter)")
            #expect(
                view.problems.isEmpty, "\(translation.language), \(strip): \(view.problems.joined(separator: "; "))")
        }
    }
    agents.preferences.isEnabled = false
    await agents.apply()
}

@Test(
    "each update strip fits 940×600 in every language, the longest included, under the paused-agent strip",
    .spec("UPD-01", "UPD-02", "UI-01"), .timeLimit(.minutes(3)), arguments: translatedMacs)
nonisolated func updateStripsFitInEveryLanguage(mac: [String]) async {
    await #expect(processExitsWith: .success) { [mac = mac as [String]] in try await expectStripsToFit(onMac: mac) }
}

@MainActor
private func expectGeneralToFit(onMac languages: [String]) async throws {
    try setUpMac(languages: languages)
    for translation in try Translation.all(readingLike: languages[0]) {
        try translation.show()
        let width = SettingsLayout.sheetWidth
        let (host, form) = try await generalWithUpdates(width: width)
        var view = TranslatedView(host, isRightToLeft: Translation.readsRightToLeft(languages[0]))
        let name = try translation.text("updates.dailyCheckSwitch")
        let toggle = view.frame(AXID.Updates.settingsToggle, named: name)
        let header = view.text(try translation.text("updates.section"), .body.weight(.semibold), until: width)
        let title = view.text(name, .body, until: toggle.minX - Spacing.s)
        let explanation = view.text(
            try translation.text("updates.dailyCheckExplanation"), .subheadline, until: width - title.minX)
        view.check(title.minY > header.maxY && explanation.minY > title.maxY, "\(header), \(title), \(explanation)")
        // All of it is in view, down to the last line.
        let content = try #require(form.documentView).frame.height
        let visible = min(form.contentSize.height, SettingsLayout.generalHeight(showsUpdates: true))
        view.check(content <= visible, "\(content) pt of General in \(visible)")
        view.check(explanation.maxY <= visible, "the explanation ends at \(explanation.maxY)")
        let problems = view.problems + controlsThatDontFit(in: host)
        #expect(problems.isEmpty, "\(translation.language): \(problems.joined(separator: "; "))")
    }
}

@Test(
    "Settings ▸ General with Updates fits in every language without scrolling, and VoiceOver names its switch",
    .spec("UPD-02"), .timeLimit(.minutes(3)), arguments: translatedMacs)
nonisolated func generalFitsInEveryLanguage(mac: [String]) async {
    await #expect(processExitsWith: .success) { [mac = mac as [String]] in try await expectGeneralToFit(onMac: mac) }
}

@MainActor
private func expectNames(onMac languages: [String]) async throws {
    try setUpMac(languages: languages)
    for translation in try Translation.all(readingLike: languages[0]) {
        try translation.show()
        let shown = ShownStrip()
        let strips = StripByStrip(shown: shown) { if let updates = $0 { UpdateBanner(updates: updates) } }
        let host = await hostView(strips, size: CGSize(width: MainWindowLayout.detailMinWidth, height: 160))
        for strip in UpdateStripCase.allCases {
            shown.updates = try await strip.shown()
            await settle(host)
            let spoken = hostedElements(in: host, spokenOnly: true)
            let controls = spoken.filter { $0.role == NSAccessibility.Role.button.rawValue }.map(\.label)
            let names = try strip.buttons(in: translation).map { $0[1] }
            #expect(controls == names, "\(translation.language), \(strip)")
            let title = try strip.texts(in: translation)[0]
            #expect(
                spoken.first { $0.identifier == AXID.Updates.banner }?.label == title,
                "\(translation.language), \(strip)")
        }
    }
}

@Test(
    "VoiceOver names each update strip and finds exactly its buttons, by their names, in every language",
    .spec("UPD-01", "UPD-02"), .timeLimit(.minutes(3)), arguments: translatedMacs)
nonisolated func updateControlsAreNamedInEveryLanguage(mac: [String]) async {
    await #expect(processExitsWith: .success) { [mac = mac as [String]] in try await expectNames(onMac: mac) }
}
