import BisonAXID
import BisonDomain
import BisonFeatures
import SuiteCore
import SuiteDesign
import SwiftUI

/// The connections sidebar: connection ▸ database ▸ collection, loaded lazily on expand (UI-02).
struct SidebarView: View {
    @Bindable var model: WorkspaceModel
    /// Whether the app has a Query Builder to open (the row sits at the top of the sidebar, QRY-09).
    var showsQueryBuilder = false
    /// The Dashboards section under it (DSH-01), when the app has dashboards.
    var dashboards: DashboardsModel?
    @FocusState private var isListFocused: Bool

    var body: some View {
        // The filter sits under the list rather than over it: rows scrolled under an inset showed through the
        // field, and a selected row could end up hidden behind it (App Review, Guideline 4).
        VStack(spacing: 0) {
            list
            SidebarFilterField(text: $model.filterText)
        }
    }

    private var list: some View {
        // A row selected from elsewhere (a new connection, Recents, an agent) scrolls into view: a new connection's
        // row was left selected below the visible rows. A row that only appears later (its database still listing
        // its collections) scrolls into view when it does.
        ScrollViewReader { proxy in
            rows.onChange(of: reveal) { _, reveal in
                guard let selection = reveal.selection, reveal.isListed else { return }
                proxy.scrollTo(selection)
            }
        }
    }

    private var reveal: SelectionReveal {
        SelectionReveal(selection: model.selection, isListed: model.selection.map(model.isListed) ?? false)
    }

    private var rows: some View {
        List(selection: $model.selection) {
            if showsQueryBuilder {
                Label(
                    String(localized: "common.queryBuilder", defaultValue: "Query Builder"),
                    systemImage: "text.magnifyingglass"
                )
                .sidebarRow(SidebarSelection.queryBuilder)
                .help(
                    String(
                        localized: "sidebar.writeAndRunQueries",
                        defaultValue: "Write and run queries on any collection, and open saved ones")
                )
                .accessibilityIdentifier(AXID.Sidebar.queryBuilder)
            }
            if let dashboards, model.filterText.isEmpty {
                DashboardsSection(dashboards: dashboards)
            }
            if model.filterText.isEmpty, !model.recentTabs.isEmpty {
                Section {
                    ForEach(model.recentTabs) { tab in RecentRow(tab: tab, model: model) }
                } header: {
                    Text(String(localized: "sidebar.recents", defaultValue: "Recents"))
                        .accessibilityIdentifier(AXID.Sidebar.recents)
                }
            }
            ForEach(model.connectionGroups) { group in
                Section {
                    ForEach(group.connections) { node in
                        DisclosureGroup(isExpanded: connectionExpanded(node.id)) {
                            ConnectionChildren(node: node, model: model)
                        } label: {
                            ConnectionLabel(node: node, isSelected: model.selection == .connection(node.id))
                                .sidebarRow(SidebarSelection.connection(node.id))
                                .contextMenu { ConnectionMenu(node: node, model: model) }
                        }
                    }
                } header: {
                    // On the header only: an identifier on the Section would leak to every row inside it.
                    Text(group.folder ?? String(localized: "sidebar.connections", defaultValue: "Connections"))
                        .accessibilityIdentifier(AXID.Sidebar.folder(group.folder ?? ""))
                }
            }
        }
        .listStyle(.sidebar)
        // On the list itself: on a container holding the filter too, it named the filter field "sidebar.list".
        .accessibilityIdentifier(AXID.Sidebar.list)
        .focused($isListFocused)
        // Tab moves on into the pane on screen (QA F-M16-1: Tab only went round the sidebar and its filter).
        .onKeyPress(.tab) {
            // Where the pane has nothing to focus, Tab goes on as usual (to the filter field).
            model.focusDetail() ? .handled : .ignored
        }
        .onChange(of: model.sidebarFocusRequest) { isListFocused = true }
        .overlay {
            // A filter that matches nothing says so, rather than leaving an empty heading (QA F-M4-4).
            if model.isFiltering, model.visibleConnections.isEmpty {
                ContentUnavailableView.search(text: model.filterText)
                    .accessibilityIdentifier(AXID.Sidebar.noResults)
            }
        }
    }

    private func connectionExpanded(_ id: UUID) -> Binding<Bool> {
        Binding(
            get: { model.expandedConnections.contains(id) || model.isFiltering },
            set: { model.expand($0, connection: id) }
        )
    }
}

/// The sidebar's filter, at its foot like Xcode's navigator filters: a labelled field (`.searchable` gave VoiceOver
/// only its placeholder, QA F-M4-10) that Escape clears.
private struct SidebarFilterField: View {
    @Binding var text: String

    var body: some View {
        SearchField(
            text: $text, systemImage: "line.3.horizontal.decrease.circle",
            clearLabel: String(localized: "sidebar.clearFilter", defaultValue: "Clear Filter"),
            clearIdentifier: AXID.Sidebar.clearFilter
        ) {
            TextField(String(localized: "sidebar.filter", defaultValue: "Filter"), text: $text)
                .accessibilityLabel(String(localized: "sidebar.filterSidebar", defaultValue: "Filter sidebar"))
                .accessibilityIdentifier(AXID.Sidebar.filter)
                .onExitCommand { text = "" }
        }
        .padding(Spacing.s)
    }
}

private struct ConnectionChildren: View {
    let node: ConnectionNode
    let model: WorkspaceModel

    var body: some View {
        switch node.state {
        case .disconnected:
            EmptyView()
        case .connecting:
            LoadingRow(title: String(localized: "sidebar.connectingEllipsis", defaultValue: "Connecting…"))
        case .failed(let problem):
            ErrorRow(problem: problem) { Task { await model.connect(node.id) } }
        case .connected:
            if node.databases.isEmpty {
                Text(String(localized: "sidebar.noDatabases", defaultValue: "No databases"))
                    .foregroundStyle(.secondary)
            }
            ForEach(node.databases) { database in
                DisclosureGroup(isExpanded: databaseExpanded(database)) {
                    DatabaseChildren(connection: node, database: database, model: model)
                } label: {
                    Label(database.info.name, systemImage: "cylinder")
                        .lineLimit(1)
                        .sidebarRow(SidebarSelection.database(node.id, database.info.name))
                        .contextMenu {
                            SidebarDatabaseMenu(connection: node.id, database: database.info.name, model: model)
                        }
                        .accessibilityIdentifier(
                            AXID.Sidebar.database(database.info.name, connection: node.profile.name))
                }
            }
        }
    }

    /// Filtering opens only databases whose collections are loaded: nothing would load the others.
    private func databaseExpanded(_ database: DatabaseNode) -> Binding<Bool> {
        let name = database.info.name
        return Binding(
            get: { model.isExpanded(database, connection: node.id) },
            set: { model.expand($0, database: name, connection: node.id) }
        )
    }
}

private struct DatabaseChildren: View {
    let connection: ConnectionNode
    let database: DatabaseNode
    let model: WorkspaceModel

    var body: some View {
        switch database.collections {
        case .idle:
            // Open but not loading (revealed, or reconnected): it loads now rather than spin forever.
            LoadingRow(title: String(localized: "sidebar.loading", defaultValue: "Loading…"))
                .task { await model.loadCollections(database: database.info.name, connection: connection.id) }
        case .loading:
            LoadingRow(title: String(localized: "sidebar.loading", defaultValue: "Loading…"))
        case .failed(let problem):
            ErrorRow(problem: problem) {
                Task { await model.loadCollections(database: database.info.name, connection: connection.id) }
            }
        case .loaded(let collections):
            if collections.isEmpty {
                Text(String(localized: "sidebar.noCollections", defaultValue: "No collections"))
                    .foregroundStyle(.secondary)
            }
            ForEach(collections, id: \.name) { collection in
                let kind = WorkspaceTab.Kind.collection(
                    connection: connection.id, database: database.info.name, collection: collection.name)
                DisclosureGroup(isExpanded: collectionExpanded(kind)) {
                    ForEach(CollectionSection.allCases, id: \.self) { section in
                        Label(section.title, systemImage: section.symbolName)
                            .sidebarRow(
                                SidebarSelection.section(
                                    connection.id, database: database.info.name, collection: collection.name, section)
                            )
                            .accessibilityIdentifier(
                                AXID.Sidebar.section(
                                    database.info.name, collection.name, section.rawValue,
                                    connection: connection.profile.name))
                    }
                } label: {
                    Label(collection.name, systemImage: collection.kind.symbolName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(collection.kind.help(name: collection.name))
                        .sidebarRow(
                            SidebarSelection.collection(
                                connection.id, database: database.info.name, name: collection.name)
                        )
                        .contextMenu { SidebarCollectionMenu(kind: kind, name: collection.name, model: model) }
                        // The kind is part of what the row is (QA F-M4-8): "paid_orders, view".
                        .accessibilityValue(collection.kind.accessibilityKind)
                        .accessibilityIdentifier(
                            AXID.Sidebar.collection(
                                database.info.name, collection.name, connection: connection.profile.name))
                }
            }
        }
    }
}

extension DatabaseChildren {
    fileprivate func collectionExpanded(_ kind: WorkspaceTab.Kind) -> Binding<Bool> {
        Binding(
            get: { model.expandedCollections.contains(kind) },
            set: { model.setExpanded($0, collection: kind) }
        )
    }
}

/// A recently visited collection. A button rather than a selectable row, so the highlight stays on the collection's
/// own row in the tree.
private struct RecentRow: View {
    let tab: WorkspaceTab
    let model: WorkspaceModel

    var body: some View {
        Button {
            model.activate(tab.id)
        } label: {
            Label {
                HStack(spacing: Spacing.xs) {
                    // A plain button in a sidebar dims its label; the collection name is the primary text. It keeps
                    // its room first: the connection's name gives way (both read "bso…ypes Tes…ster").
                    Text(tab.title).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
                        .layoutPriority(1)
                    Text(location)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            } icon: {
                Image(systemName: tab.section.symbolName)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(Text(verbatim: "\(location) › \(tab.namespace.description) · \(tab.section.title)"))
        .accessibilityIdentifier(
            AXID.Sidebar.recent(tab.namespace.database, tab.namespace.collection, connection: location))
    }

    private var location: String { model.node(tab.connectionID)?.profile.name ?? "" }
}

struct ConnectionLabel: View {
    let node: ConnectionNode
    /// The row is the sidebar's selection, drawn on the highlight.
    var isSelected = false

    /// What colors the server icon.
    enum IconColor: Equatable {
        /// Whatever the row's text uses: white on the accent highlight, the primary color otherwise.
        case text
        case accent
        case connection(ConnectionColor)
    }

    /// The connection's color, or the accent color without one. On the selected row the icon follows the text, as the
    /// other sidebar icons do: the highlight is the accent color itself, so a tinted icon would all but vanish into it.
    static func iconColor(_ color: ConnectionColor, isSelected: Bool) -> IconColor {
        if isSelected { return .text }
        return color == .none ? .accent : .connection(color)
    }

    var body: some View {
        // The whole environment word when the name fits beside it; in a narrow sidebar its letter (D, S or P, with the
        // word as its tooltip), so the name keeps the room (both were cut off: "Test Cl…" "DEVELOPME…").
        ViewThatFits(in: .horizontal) {
            row(compactBadge: false)
            row(compactBadge: true)
        }
        // After combining: help given to the row's children first was joined once per child ("host, host", QA F-M2-2).
        .accessibilityElement(children: .combine)
        .help(node.profile.displayHostWithTunnel)
        .accessibilityIdentifier(AXID.Sidebar.connection(node.profile.name))
    }

    private func row(compactBadge: Bool) -> some View {
        HStack(spacing: Spacing.xs) {
            Label {
                Text(node.profile.name)
                    .lineLimit(1)
            } icon: {
                icon
            }
            Spacer(minLength: Spacing.xs)
            // The row's baseline stays the name's: the sidebar lines the disclosure chevron up with it, and the status dot's
            // own baseline (3 pt higher), the lock's and the badge's lifted the chevron off the row's center.
            if node.profile.isReadOnly {
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(String(localized: "sidebar.readOnly", defaultValue: "Read-only"))
                    .accessibilityLabel(String(localized: "sidebar.readOnly", defaultValue: "Read-only"))
                    .excludedFromFirstTextBaseline()
            }
            ConnectionStateIndicator(
                state: node.state, tunnel: node.tunnel,
                unreachableHost: node.isUnreachable ? node.profile.displayHost : nil
            )
            .excludedFromFirstTextBaseline()
            if node.profile.environment != .none {
                EnvironmentBadge(DeploymentEnvironment(node.profile.environment), compact: compactBadge)
                    .excludedFromFirstTextBaseline()
            }
        }
    }

    @ViewBuilder private var icon: some View {
        let image = Image(systemName: "server.rack")
        switch Self.iconColor(node.profile.color, isSelected: isSelected) {
        // No style of its own: the list gives it the row's text color, as it does the label.
        case .text: image
        case .accent: image.foregroundStyle(.tint)
        case .connection(let color): image.foregroundStyle(color.swatch)
        }
    }
}

/// Connection status: never color alone — a symbol shape plus an accessibility label.
struct ConnectionStateIndicator: View {
    let state: ConnectionNode.State
    /// Through SSH: a tunnel restarting after a drop shows instead of "connected" (CONN-16).
    var tunnel: SSHTunnelStatus? = nil
    /// Connected, but no server answers now (QA F-M18-2): the host, said instead of "connected".
    var unreachableHost: String? = nil

    var body: some View {
        switch state {
        case .disconnected:
            EmptyView()
        case .connecting:
            ProgressView()
                .controlSize(.mini)
                .accessibilityLabel(String(localized: "sidebar.connectingLabel", defaultValue: "Connecting"))
        case .connected:
            if case .reconnecting(let attempt, let problem)? = tunnel {
                let text = String(
                    localized: "sidebar.tunnelReconnecting",
                    defaultValue: "\(problem.title). Reconnecting the SSH tunnel (attempt \(attempt))…")
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .help(text)
                    .accessibilityLabel(text)
            } else if let host = unreachableHost {
                let text = String(
                    localized: "sidebar.serverUnreachable",
                    defaultValue: "Can't reach \(host) now. Tallhorn reconnects when it's back.")
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .help(text)
                    .accessibilityLabel(text)
            } else {
                Image(systemName: "circle.fill")
                    .font(.system(size: 6))
                    .foregroundStyle(.green)
                    .accessibilityLabel(String(localized: "sidebar.connected", defaultValue: "Connected"))
            }
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
                .accessibilityLabel(String(localized: "sidebar.connectionFailed", defaultValue: "Connection failed"))
        }
    }
}

/// A connection's context menu in the sidebar (UI-02): what it offers depends on the connection's state.
struct ConnectionMenu: View {
    let node: ConnectionNode
    let model: WorkspaceModel

    var body: some View {
        switch node.state {
        case .connected:
            Button(String(localized: "common.refresh", defaultValue: "Refresh")) {
                Task { await model.refresh(node.id) }
            }
            .accessibilityIdentifier(AXID.Sidebar.menuRefresh)
            Button(String(localized: "sidebar.disconnect", defaultValue: "Disconnect")) {
                Task { await model.disconnect(node.id) }
            }
            .accessibilityIdentifier(AXID.Sidebar.menuDisconnect)
        case .connecting:
            Button(String(localized: "sidebar.cancelConnecting", defaultValue: "Cancel Connecting")) {
                Task { await model.disconnect(node.id) }
            }
            .accessibilityIdentifier(AXID.Sidebar.menuCancelConnecting)
        case .disconnected, .failed:
            Button(String(localized: "common.connect", defaultValue: "Connect")) {
                Task { await model.setExpanded(true, connection: node.id) }
            }
            .accessibilityIdentifier(AXID.Sidebar.menuConnect)
        }
        Divider()
        Button(String(localized: "sidebar.edit", defaultValue: "Edit…")) { model.beginEditing(node.id) }
            .accessibilityIdentifier(AXID.Sidebar.menuEdit)
        Button(String(localized: "sidebar.duplicate", defaultValue: "Duplicate")) { model.beginDuplicate(node.id) }
            .accessibilityIdentifier(AXID.Sidebar.menuDuplicate)
        Divider()
        Button(String(localized: "sidebar.delete", defaultValue: "Delete…"), role: .destructive) {
            model.requestDelete(node.id)
        }
        .accessibilityIdentifier(AXID.Sidebar.menuDelete)
    }
}

/// A database row's context menu (QA F-M4-9): its overview, reloading its collections, its name.
struct SidebarDatabaseMenu: View {
    let connection: UUID
    let database: String
    let model: WorkspaceModel
    var pasteboard = NSPasteboard.general

    var body: some View {
        Button(String(localized: "sidebar.showOverview", defaultValue: "Show Overview")) {
            model.selection = .database(connection, database)
        }
        Button(String(localized: "sidebar.refreshCollections", defaultValue: "Refresh Collections")) {
            Task { await model.loadCollections(database: database, connection: connection, reload: true) }
        }
        Divider()
        Button(String(localized: "sidebar.copyName", defaultValue: "Copy Name")) {
            pasteboard.clearContents()
            pasteboard.setString(database, forType: .string)
        }
    }
}

/// A collection row's context menu (QA F-M4-9), like the database overview's: open a section, copy the name.
struct SidebarCollectionMenu: View {
    let kind: WorkspaceTab.Kind
    let name: String
    let model: WorkspaceModel
    var pasteboard = NSPasteboard.general

    var body: some View {
        ForEach(CollectionSection.allCases, id: \.self) { section in
            Button(String(localized: "sidebar.openSection", defaultValue: "Open \(section.title)")) {
                guard case .collection(let connection, let database, let collection) = kind else { return }
                model.selection = .section(connection, database: database, collection: collection, section)
            }
        }
        Divider()
        Button(String(localized: "sidebar.copyName", defaultValue: "Copy Name")) {
            pasteboard.clearContents()
            pasteboard.setString(name, forType: .string)
        }
    }
}

private struct LoadingRow: View {
    let title: String

    var body: some View {
        HStack(spacing: Spacing.s) {
            ProgressView().controlSize(.small)
            Text(title).foregroundStyle(.secondary)
        }
        .accessibilityContainer(AXID.Sidebar.loading, label: title)
    }
}

private struct ErrorRow: View {
    let problem: Problem
    let retry: () -> Void

    var body: some View {
        HStack(spacing: Spacing.xs) {
            Label(problem.title, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help([problem.message, problem.recoverySuggestion].compactMap { $0 }.joined(separator: " "))
            Spacer(minLength: 0)
            Button(String(localized: "sidebar.retry", defaultValue: "Retry"), action: retry)
                .buttonStyle(.borderless)
                .controlSize(.small)
                .accessibilityIdentifier(AXID.Sidebar.retry)
        }
        .accessibilityContainer(AXID.Sidebar.error, label: problem.title)
    }
}

extension CollectionSection {
    var symbolName: String {
        switch self {
        case .documents: "curlybraces"
        case .aggregation: "line.3.horizontal.decrease"
        case .indexes: "list.bullet.indent"
        }
    }
}

extension CollectionInfo.Kind {
    var symbolName: String {
        switch self {
        case .collection: "tablecells"
        case .view: "eye"
        case .timeseries: "chart.line.uptrend.xyaxis"
        }
    }

    func help(name: String) -> String {
        switch self {
        case .collection: name
        case .view: String(localized: "sidebar.view", defaultValue: "\(name) (view)")
        case .timeseries: String(localized: "sidebar.timeSeries", defaultValue: "\(name) (time series)")
        }
    }

    /// What VoiceOver adds after the name: nothing for a plain collection.
    var accessibilityKind: String {
        switch self {
        case .collection: ""
        case .view: String(localized: "sidebar.kindView", defaultValue: "view")
        case .timeseries: String(localized: "sidebar.kindTimeSeries", defaultValue: "time series collection")
        }
    }
}

extension DeploymentEnvironment {
    init(_ environment: ConnectionEnvironment) {
        switch environment {
        case .none: self = .none
        case .development: self = .development
        case .staging: self = .staging
        case .production: self = .production
        }
    }
}

/// The dashboards in the folder, with New, the folder commands and a per-dashboard menu (DSH-01, DSH-06).
private struct DashboardsSection: View {
    let dashboards: DashboardsModel

    var body: some View {
        Section {
            ForEach(dashboards.listedSummaries) { summary in
                Label(
                    summary.title,
                    systemImage: summary.problem == nil ? "rectangle.3.group" : "exclamationmark.triangle"
                )
                .lineLimit(1)
                .sidebarRow(SidebarSelection.dashboard(summary.id))
                .help(summary.problem ?? summary.title)
                .contextMenu {
                    Button(String(localized: "sidebar.duplicate", defaultValue: "Duplicate")) {
                        Task { await dashboards.duplicate(summary.id) }
                    }
                    if let file = dashboards.fileURL(for: summary.id) {
                        Button(String(localized: "sidebar.showInFinder", defaultValue: "Show in Finder")) {
                            NSWorkspace.shared.activateFileViewerSelecting([file])
                        }
                    }
                    Divider()
                    Button(String(localized: "sidebar.moveToTrash", defaultValue: "Move to Trash"), role: .destructive)
                    {
                        Task { await dashboards.delete(summary.id) }
                    }
                }
                .accessibilityIdentifier(AXID.Sidebar.dashboard(summary.id))
            }
            if dashboards.summaries.isEmpty {
                Button(String(localized: "common.newDashboard", defaultValue: "New Dashboard")) {
                    Task { await dashboards.create() }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier(AXID.Sidebar.newDashboard)
            }
        } header: {
            Text(String(localized: "sidebar.dashboards", defaultValue: "Dashboards"))
                .help(
                    dashboards.folderPath.map {
                        String(localized: "sidebar.dashboardsIn", defaultValue: "Dashboards in \($0)")
                    } ?? ""
                )
                .contextMenu { DashboardFolderCommands(dashboards: dashboards) }
                .accessibilityIdentifier(AXID.Sidebar.dashboards)
        }
        // Only the list: this runs whenever the section's views appear, and the open dashboard's file is re-read (and
        // run) on Reload or when it's reopened (DSH-01), never because rows appeared, e.g. after an agent's call.
        .task { await dashboards.refreshList() }
    }
}

/// The dashboards folder's commands: in the Dashboards header's context menu and the Dashboard menu.
struct DashboardFolderCommands: View {
    let dashboards: DashboardsModel
    /// The Dashboard menu brings back a closed main window, which holds the folder panel; the sidebar's own menu
    /// is already in it.
    var showMainWindow: () -> Void = {}

    var body: some View {
        Button(String(localized: "sidebar.openDashboardsFolder", defaultValue: "Open Dashboards Folder…")) {
            showMainWindow()
            dashboards.isChoosingFolder = true
        }
        if dashboards.library.folder != nil, !dashboards.library.isDefaultFolder {
            Button(
                String(localized: "sidebar.useBisonsDashboardsFolder", defaultValue: "Use Tallhorn's Dashboards Folder")
            ) { Task { await dashboards.useDefaultFolder() } }
        }
        if let folder = dashboards.library.folder {
            Button(
                String(localized: "sidebar.showDashboardsFolderIn", defaultValue: "Show Dashboards Folder in Finder")
            ) {
                NSWorkspace.shared.activateFileViewerSelecting([folder])
            }
        }
        Button(String(localized: "sidebar.reloadDashboards", defaultValue: "Reload Dashboards")) {
            Task { await dashboards.reload() }
        }
    }
}

extension View {
    /// A sidebar row: selectable as `selection`, and found by it to scroll it into view.
    fileprivate func sidebarRow(_ selection: SidebarSelection) -> some View {
        id(selection).tag(selection)
    }
}

/// The selection, and whether its row is in the list yet.
private struct SelectionReveal: Equatable {
    let selection: SidebarSelection?
    let isListed: Bool
}
