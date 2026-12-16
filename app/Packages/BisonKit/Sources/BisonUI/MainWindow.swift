import BisonAXID
import BisonDomain
import BisonFeatures
import SuiteCore
import SuiteDesign
import SwiftUI

/// The main window's sizes. The detail column has a minimum of its own, the width its widest screen needs (the
/// Documents query bar with its options, and its status bar in JSON mode), so neither a narrow window nor a wide
/// sidebar can squeeze a screen until it runs off the window's edges (App Review, Guideline 4). The window's minimum
/// follows from the two columns'.
enum MainWindowLayout {
    static let sidebarMinWidth: CGFloat = 220
    static let sidebarIdealWidth: CGFloat = 260
    static let sidebarMaxWidth: CGFloat = 400
    static let detailMinWidth: CGFloat = 720
    static let detailIdealWidth: CGFloat = 940
    static let minWidth = sidebarMinWidth + detailMinWidth
    static let minHeight: CGFloat = 600
    /// The size a new main window opens at: both columns at their ideal widths.
    static let defaultSize = CGSize(width: sidebarIdealWidth + detailIdealWidth, height: 760)
}

/// The main window: connections sidebar + detail (UI-01).
public struct MainWindow: View {
    @Bindable private var model: WorkspaceModel
    private let agents: AgentsHost?
    private let queryBuilder: QueryBuilderModel?
    private let dashboards: DashboardsModel?
    private let updates: UpdatesModel?
    @Environment(\.undoManager) private var undoManager

    public init(
        model: WorkspaceModel, agents: AgentsHost? = nil, queryBuilder: QueryBuilderModel? = nil,
        dashboards: DashboardsModel? = nil, updates: UpdatesModel? = nil
    ) {
        self.model = model
        self.agents = agents
        self.queryBuilder = queryBuilder
        self.dashboards = dashboards
        self.updates = updates
    }

    public var body: some View {
        NavigationSplitView {
            SidebarView(model: model, showsQueryBuilder: queryBuilder != nil, dashboards: dashboards)
                .navigationSplitViewColumnWidth(
                    min: MainWindowLayout.sidebarMinWidth, ideal: MainWindowLayout.sidebarIdealWidth,
                    max: MainWindowLayout.sidebarMaxWidth)
        } detail: {
            VStack(spacing: 0) {
                EnvironmentBar(profile: model.selection?.connectionID.flatMap { model.node($0)?.profile })
                if let agents, let paused = agents.pausedClient {
                    PausedClientBanner(
                        paused: paused, resume: agents.resumePausedClient, dismiss: agents.dismissPausedClient)
                }
                if let updates { UpdateBanner(updates: updates) }
                DetailView(model: model, queryBuilder: queryBuilder, dashboards: dashboards)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationSplitViewColumnWidth(
                min: MainWindowLayout.detailMinWidth, ideal: MainWindowLayout.detailIdealWidth)
        }
        .frame(minWidth: MainWindowLayout.minWidth, minHeight: MainWindowLayout.minHeight)
        .environment(agents)
        .navigationTitle(title)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    NewItemCommands(model: model, queryBuilder: queryBuilder, dashboards: dashboards)
                } label: {
                    Label(String(localized: "mainWindow.new", defaultValue: "New"), systemImage: "plus")
                }
                .menuIndicator(.hidden)
                .help(
                    String(
                        localized: "mainWindow.newConnectionDashboardOr",
                        defaultValue: "New connection, dashboard or query")
                )
                .accessibilityIdentifier(AXID.Main.toolbarNew)
            }
        }
        .sheet(item: $model.pendingLink) { pending in
            LinkPrefillSheet(
                pending: pending, confirm: { Task { await model.confirmPendingLink() } },
                cancel: { model.cancelPendingLink() })
        }
        .onOpenURL { url in Task { await model.open(url) } }
        // Dashboards register their edits (an agent's too) with the window's Undo, on screen or not (DSH-06, DSH-07).
        .onAppear { dashboards?.undoManager = undoManager }
        .onChange(of: undoManager) { dashboards?.undoManager = undoManager }
        // A dashboard opened here runs its widgets on behalf of whoever selected it: an agent's selection never gets
        // a question about an SSH server's key asked (CONN-16).
        .task(id: model.selection) {
            await ConnectInitiator.$current.withValue(model.selectionInitiator) { await dashboards?.openSelection() }
        }
        .fileImporter(isPresented: choosingFolder, allowedContentTypes: [.folder]) { result in
            Task { await dashboards?.useFolder(from: result.mapError { $0 }) }
        }
        .sheet(item: $model.editor) { editor in
            ConnectionEditorSheet(editor: editor, workspace: model)
        }
        // CONN-16: connecting from the window waits for the user's answer about an SSH server's key. Only the
        // window's own questions show here, and only with no sheet up (the window can't show two); the editor and the
        // widget builder ask theirs themselves. Only the prompt's buttons answer it, so the setter has nothing to do.
        .sheet(
            item: Binding(get: { showsHostKeyQuestions ? model.hostKeyPrompt(on: .mainWindow) : nil }, set: { _ in })
        ) { prompt in
            HostKeyPromptSheet(prompt: prompt) { trust in model.answerHostKey(prompt.id, trust: trust) }
        }
        .confirmationDialog(
            deletionTitle, isPresented: deletionBinding, titleVisibility: .visible
        ) {
            Button(String(localized: "common.delete", defaultValue: "Delete"), role: .destructive) {
                // Capture now: dismissing the dialog clears `pendingDeletion` before the task runs.
                guard let id = model.pendingDeletion else { return }
                Task { await model.confirmDelete(id) }
            }
            .accessibilityIdentifier(AXID.Dialog.confirmDelete)
            Button(String(localized: "common.cancel", defaultValue: "Cancel"), role: .cancel) { model.cancelDelete() }
                .accessibilityIdentifier(AXID.Dialog.cancelDelete)
        } message: {
            Text(
                String(
                    localized:
                        "mainWindow.theConnectionAndIts",
                    defaultValue:
                        "The connection and its saved password are removed from Tallhorn. Data on the server isn't affected."
                ))
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let problem = model.problem {
                ProblemBanner(problem: problem) { model.problem = nil }
            }
        }
    }

    private var title: String {
        let bison = String(localized: "mainWindow.bison", defaultValue: "Tallhorn")
        switch model.selection {
        case nil:
            return bison
        case .queryBuilder:
            return String(localized: "common.queryBuilder", defaultValue: "Query Builder")
        case .dashboard(let id):
            // The title follows the selection (UI-03; QA F-M12-2 read "Dashboards").
            return dashboards?.title(of: id) ?? String(localized: "mainWindow.dashboards", defaultValue: "Dashboards")
        case .connection(let id):
            return model.node(id)?.profile.name ?? bison
        case .database(let id, let database):
            return model.node(id) == nil ? bison : database
        case .collection(let id, _, let name), .section(let id, _, let name, _):
            return model.node(id) == nil ? bison : name
        }
    }

    /// Whether the window may show its host-key question: not while another sheet is up over it.
    private var showsHostKeyQuestions: Bool {
        model.editor == nil && model.pendingLink == nil && dashboards?.current?.builder == nil
    }

    private var choosingFolder: Binding<Bool> {
        Binding(get: { dashboards?.isChoosingFolder ?? false }, set: { dashboards?.isChoosingFolder = $0 })
    }

    private var deletionTitle: String {
        let name = model.pendingDeletion.flatMap { model.node($0)?.profile.name } ?? ""
        return String(localized: "mainWindow.delete", defaultValue: "Delete “\(name)”?")
    }

    private var deletionBinding: Binding<Bool> {
        Binding(get: { model.pendingDeletion != nil }, set: { if !$0 { model.cancelDelete() } })
    }
}

/// What the toolbar's + creates (and the File menu's New items).
struct NewItemCommands: View {
    let model: WorkspaceModel
    var queryBuilder: QueryBuilderModel?
    var dashboards: DashboardsModel?

    var body: some View {
        Button(String(localized: "mainWindow.newConnection", defaultValue: "New Connection…")) {
            model.beginNewConnection()
        }
        .accessibilityIdentifier(AXID.Main.newConnectionItem)
        if let dashboards {
            Button(String(localized: "common.newDashboard", defaultValue: "New Dashboard")) {
                Task { await dashboards.create() }
            }
            .accessibilityIdentifier(AXID.Main.newDashboardItem)
            Button(String(localized: "mainWindow.openDashboardsFolder", defaultValue: "Open Dashboards Folder…")) {
                dashboards.isChoosingFolder = true
            }
            .accessibilityIdentifier(AXID.Main.openDashboardsItem)
        }
        if let queryBuilder {
            Button(String(localized: "mainWindow.newQuery", defaultValue: "New Query")) {
                queryBuilder.newQuery()
                model.selection = .queryBuilder
            }
            .accessibilityIdentifier(AXID.Main.newQueryItem)
        }
    }
}

/// The detail pane for the current sidebar selection.
struct DetailView: View {
    let model: WorkspaceModel
    var queryBuilder: QueryBuilderModel?
    var dashboards: DashboardsModel?

    /// The dashboard pane is for a selected dashboard.
    static func showsDashboard(_ selection: SidebarSelection?) -> Bool {
        if case .dashboard? = selection { return true }
        return false
    }

    var body: some View {
        if model.selection == .queryBuilder, let queryBuilder {
            QueryBuilderView(model: queryBuilder)
                // Tab from the sidebar lands in the editor (QA F-M16-1).
                .onChange(of: model.detailFocusRequest) { queryBuilder.focusEditor() }
        } else if let dashboards, Self.showsDashboard(model.selection) {
            DashboardDetail(dashboards: dashboards, workspace: model)
        } else if model.hasNoConnections {
            ContentUnavailableView {
                Label(
                    String(localized: "mainWindow.noConnectionsYet", defaultValue: "No Connections Yet"),
                    systemImage: "cylinder.split.1x2")
            } description: {
                Text(
                    String(
                        localized: "mainWindow.addAMongodbConnection",
                        defaultValue: "Add a MongoDB connection to start browsing your data."))
            } actions: {
                Button(String(localized: "mainWindow.newConnection", defaultValue: "New Connection…")) {
                    model.beginNewConnection()
                }
                .prominentActionStyle()
                .controlSize(.large)
                .accessibilityIdentifier(AXID.Main.newConnectionButton)
            }
            .accessibilityContainer(
                AXID.Main.emptyState,
                label: String(localized: "mainWindow.noConnectionsYet", defaultValue: "No Connections Yet"))
        } else if let selection = model.selection, let id = selection.connectionID, let node = model.node(id) {
            switch selection {
            case .connection:
                if node.state == .connected, let overview = model.overview(of: node.id) {
                    ConnectionOverviewView(
                        model: overview, focusRequest: model.detailFocusRequest,
                        host: node.profile.displayHostWithTunnel
                    ) { database in
                        Task { await model.showDatabase(database, connection: node.id) }
                    }
                    .id(node.id)
                } else {
                    ConnectionDetail(node: node, model: model)
                }
            case .database(let id, let database):
                if let overview = model.overview(of: database, connection: id) {
                    DatabaseOverviewView(model: overview, focusRequest: model.detailFocusRequest) { name, section in
                        Task { await model.showCollection(name, database: database, connection: id, section: section) }
                    }
                    .id(WorkspaceModel.DatabaseKey(id, database))
                } else {
                    NotConnectedDetail(
                        title: database, systemImage: "cylinder", path: nil, node: node, model: model,
                        prompt: String(
                            localized: "mainWindow.connectToBrowseDatabase",
                            defaultValue: "Connect to browse this database.")
                    )
                    .accessibilityContainer(AXID.Detail.database, label: database)
                }
            case .collection(let id, let database, let name), .section(let id, let database, let name, _):
                let namespace = MongoNamespace(database: database, collection: name)
                if let tab = model.activeTab, let documents = model.documents(for: tab) {
                    CollectionView(workspace: model, tab: tab, documents: documents).id(tab.id)
                } else {
                    NotConnectedDetail(
                        title: name, systemImage: "tablecells", path: namespace.description, node: node, model: model,
                        prompt: String(
                            localized: "mainWindow.connectToBrowseThis",
                            defaultValue: "Connect to browse this collection.")
                    )
                    .accessibilityContainer(AXID.Documents.notConnected, label: name)
                }
            case .queryBuilder, .dashboard:
                noSelection  // unreachable: neither has a connection
            }
        } else {
            // Also when the Query Builder or a dashboard is selected in a host without them.
            noSelection
        }
    }

    private var noSelection: some View {
        ContentUnavailableView(
            String(localized: "mainWindow.noSelection", defaultValue: "No Selection"),
            systemImage: "sidebar.left",
            description: Text(
                String(
                    localized: "mainWindow.openAConnectionIn",
                    defaultValue: "Open a connection in the sidebar and choose a collection."))
        )
        .accessibilityContainer(
            AXID.Detail.noSelection, label: String(localized: "mainWindow.noSelection", defaultValue: "No Selection"))
    }
}

/// A database or collection whose connection isn't open (after relaunch, from Recents): which connection it's on (two
/// can both have `qa_shop.orders`), what that connection is doing, and how to open it (QA F-M4-1: it said only
/// "Connect", even while connecting or after a failed attempt).
private struct NotConnectedDetail: View {
    let title: String
    let systemImage: String
    /// A collection's namespace under its name; nil for a database, whose name is the title.
    let path: String?
    let node: ConnectionNode
    let model: WorkspaceModel
    let prompt: String

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: systemImage)
        } description: {
            if let path { Text(verbatim: path).font(Typography.data()) }
            Text(String(localized: "mainWindow.onConnection", defaultValue: "on “\(node.profile.name)”"))
            status
        } actions: {
            action
        }
    }

    @ViewBuilder private var status: some View {
        switch node.state {
        case .disconnected:
            Text(prompt)
        case .connecting, .connected:
            HStack(spacing: Spacing.s) {
                ProgressView().controlSize(.small)
                Text(String(localized: "mainWindow.connecting", defaultValue: "Connecting…"))
                if let since = node.connectingSince { ElapsedLabel(since: since) }
            }
        case .failed(let problem):
            Label(problem.title, systemImage: "exclamationmark.triangle.fill")
            if let suggestion = problem.recoverySuggestion { Text(suggestion) }
        }
    }

    @ViewBuilder private var action: some View {
        switch node.state {
        case .disconnected, .failed:
            Button(
                node.state == .disconnected
                    ? String(localized: "common.connect", defaultValue: "Connect")
                    : String(localized: "common.tryAgain", defaultValue: "Try Again")
            ) {
                Task { await model.setExpanded(true, connection: node.id) }
            }
            .accessibilityIdentifier(AXID.Detail.connectButton)
        case .connecting:
            Button(String(localized: "common.cancel", defaultValue: "Cancel")) {
                Task { await model.disconnect(node.id) }
            }
            .accessibilityIdentifier(AXID.Detail.cancelConnect)
        case .connected:
            EmptyView()
        }
    }
}

private struct ConnectionDetail: View {
    let node: ConnectionNode
    let model: WorkspaceModel

    static let detailsWidth: CGFloat = 360
    static let detailsMaxHeight: CGFloat = 160

    var body: some View {
        VStack(spacing: Spacing.m) {
            Image(systemName: "server.rack")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(spacing: Spacing.xs) {
                HStack(spacing: Spacing.s) {
                    Text(node.profile.name)
                        .font(.title2.weight(.semibold))
                    if node.profile.environment != .none {
                        EnvironmentBadge(DeploymentEnvironment(node.profile.environment))
                    }
                }
                Text(node.profile.displayHostWithTunnel)
                    .font(Typography.data())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            status
            action
        }
        .padding(Spacing.xxl)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityContainer(AXID.Detail.connection, label: node.profile.name)
    }

    @ViewBuilder private var status: some View {
        switch node.state {
        case .disconnected:
            Text(String(localized: "common.notConnected", defaultValue: "Not connected"))
        // Connected connections show their databases instead (ConnectionOverviewView).
        case .connecting, .connected:
            HStack(spacing: Spacing.s) {
                ProgressView().controlSize(.small)
                Text(String(localized: "mainWindow.connecting", defaultValue: "Connecting…"))
                if let since = node.connectingSince { ElapsedLabel(since: since) }
            }
        case .failed(let problem):
            VStack(spacing: Spacing.xxs) {
                Label(problem.title, systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                if let suggestion = problem.recoverySuggestion {
                    Text(suggestion)
                }
                // The raw error (an SSH server's, a driver's) for support and search, under a disclosure.
                // A fixed width and a capped, scrolling height: laid out without them, a long error grew the split
                // view far past the window, pushing the sidebar under the title bar (visual review 27c).
                if let details = problem.details {
                    DisclosureGroup(String(localized: "mainWindow.details", defaultValue: "Details")) {
                        CappedHeight(maximum: Self.detailsMaxHeight) {
                            ScrollView {
                                Text(details)
                                    .font(Typography.data())
                                    .textSelection(.enabled)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .font(.caption)
                    .frame(width: Self.detailsWidth)
                }
            }
            .multilineTextAlignment(.center)
        }
    }

    @ViewBuilder private var action: some View {
        switch node.state {
        case .disconnected, .failed:
            Button(
                node.state == .disconnected
                    ? String(localized: "common.connect", defaultValue: "Connect")
                    : String(localized: "common.tryAgain", defaultValue: "Try Again")
            ) {
                Task { await model.setExpanded(true, connection: node.id) }
            }
            .controlSize(.large)
            .accessibilityIdentifier(AXID.Detail.connectButton)
        case .connecting:
            // A host that never answers would otherwise hold "Connecting…" for the whole server selection timeout.
            Button(String(localized: "common.cancel", defaultValue: "Cancel")) {
                Task { await model.disconnect(node.id) }
            }
            .accessibilityIdentifier(AXID.Detail.cancelConnect)
        case .connected:
            EmptyView()
        }
    }
}

/// A non-modal, dismissible problem notice at the top of the window. Used instead of an alert so nothing
/// interrupts the user (and nothing alerts at launch, per the HIG).
struct ProblemBanner: View {
    let problem: Problem
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(problem.title).font(.headline)
                Text([problem.message, problem.recoverySuggestion].compactMap { $0 }.joined(separator: " "))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: Spacing.s)
            Button(String(localized: "mainWindow.dismiss", defaultValue: "Dismiss"), action: dismiss)
                .accessibilityIdentifier(AXID.Main.dismissProblem)
        }
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.s)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityContainer(AXID.Main.problemBanner, label: problem.title)
    }
}
