import AppKit
import BisonAXID
import BisonDomain
import BisonFeatures
import SuiteCore
import SuiteDesign
import SuiteUI
import SwiftUI

/// A connected deployment's databases with their sizes and totals (UI-09), shown when a connection is selected.
struct ConnectionOverviewView: View {
    @Bindable var model: ConnectionOverviewModel
    /// Raised to focus the filter field (Tab from the sidebar).
    var focusRequest = 0
    /// The deployment's host, shown after the totals.
    let host: String
    var open: (String) -> Void = { _ in }
    @State private var selection: Set<String> = []

    typealias Row = ConnectionOverviewModel.Row
    typealias Column = ConnectionOverviewModel.Column

    var body: some View {
        VStack(spacing: 0) {
            if showsHeader {
                OverviewHeader(
                    title: model.title(),
                    placeholder: String(
                        localized: "connectionOverview.databaseCountPlaceholder", defaultValue: "00 databases"),
                    subtitle: subtitle,
                    isReading: model.pendingCount > 0 && model.databases.value != nil,
                    filter: $model.filterText,
                    filterLabel: String(
                        localized: "connectionOverview.filterDatabases", defaultValue: "Filter databases"),
                    refreshHelp: String(
                        localized: "connectionOverview.reloadDatabasesAndStatistics",
                        defaultValue: "Reload databases and statistics"),
                    focusRequest: focusRequest
                ) { model.refresh() }
                if let problem = model.statsProblem {
                    StatsUnavailableBanner(
                        problem: problem,
                        message: String(
                            localized: "connectionOverview.totalsArentAvailableThis",
                            defaultValue: "Totals aren't available: this user can't read database statistics.")
                    )
                }
                Divider()
            }
            // Fill the pane so the header stays at the top whatever the content's size.
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Refresh bumps the generation: this task (the only one loading) restarts, and leaving cancels it.
        .task(id: model.loadGeneration) { await model.load() }
        .accessibilityContainer(AXID.Detail.connection, label: host)
    }

    private var subtitle: String {
        [model.subtitle(), host].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Only a list needs a count, a filter and Refresh: empty and failed states carry their own action.
    private var showsHeader: Bool {
        if let rows = model.databases.value { return !rows.isEmpty }
        return model.databases.problem == nil
    }

    @ViewBuilder private var content: some View {
        switch model.databases {
        case .failed(let problem):
            OverviewProblem(problem: problem) { model.refresh() }
        case .idle, .loading:
            DelayedProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded(let rows) where rows.isEmpty:
            ContentUnavailableView {
                Label(
                    String(localized: "connectionOverview.noDatabases", defaultValue: "No Databases"),
                    systemImage: "cylinder")
            } description: {
                Text(
                    String(
                        localized: "connectionOverview.thisUserCantSee",
                        defaultValue: "This user can't see any databases on the server."))
            } actions: {
                Button(String(localized: "common.refresh", defaultValue: "Refresh")) { model.refresh() }
                    .accessibilityIdentifier(AXID.Overview.refresh)
            }
        case .loaded:
            if model.visibleRows.isEmpty {
                ContentUnavailableView.search(text: model.filterText)
            } else {
                table
            }
        }
    }

    private var table: some View {
        Table(model.visibleRows, selection: $selection, sortOrder: sortOrder) {
            TableColumn(String(localized: "common.name", defaultValue: "Name"), sortUsing: Self.comparator(.name)) {
                row in
                Label {
                    Text(row.info.name).font(Typography.data())
                        .foregroundStyle(row.isSystem ? .secondary : .primary)
                } icon: {
                    Image(systemName: "cylinder").foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .truncationMode(.middle)
                .help(
                    row.isSystem
                        ? String(
                            localized: "connectionOverview.usedByTheServer",
                            defaultValue: "\(row.info.name) (used by the server)") : row.info.name)
            }
            // With the ~17 pt the table adds around each column, the ideals fit the default window's detail column
            // (`overviewColumnsFit`).
            // Minimums no narrower than their headers (QA 2026-11-16 B10: "Collectio…", "Storage Si…" at the minimum
            // window): narrower than that, the table scrolls sideways, as the database overview does.
            .width(min: 140, ideal: 180)
            TableColumn(
                String(localized: "connectionOverview.sizeOnDisk", defaultValue: "Size on Disk"),
                sortUsing: Self.comparator(.sizeOnDisk)
            ) { row in
                Text(DatabaseOverviewModel.bytes(row.info.sizeOnDisk)).monospacedDigit()
                    .foregroundStyle(row.info.sizeOnDisk == nil ? .tertiary : .primary)
            }
            .width(min: 90, ideal: 90)
            .alignment(.trailing)
            TableColumn(
                String(localized: "connectionOverview.collections", defaultValue: "Collections"),
                sortUsing: Self.comparator(.collections)
            ) { row in
                number(row, DatabaseOverviewModel.number(row.collectionCount))
                    .help(Self.collectionsHelp(row))
            }
            .width(min: 85, ideal: 85)
            .alignment(.trailing)
            TableColumn(
                String(localized: "common.documents", defaultValue: "Documents"), sortUsing: Self.comparator(.documents)
            ) { row in
                number(row, DatabaseOverviewModel.number(row.loaded?.objects))
            }
            .width(min: 85, ideal: 100)
            .alignment(.trailing)
            TableColumn(
                String(localized: "connectionOverview.dataSize", defaultValue: "Data Size"),
                sortUsing: Self.comparator(.dataSize)
            ) { row in
                number(row, DatabaseOverviewModel.bytes(row.loaded?.dataSize))
            }
            .width(min: 75, ideal: 90)
            .alignment(.trailing)
            TableColumn(
                String(localized: "connectionOverview.storageSize", defaultValue: "Storage Size"),
                sortUsing: Self.comparator(.storageSize)
            ) { row in
                number(row, DatabaseOverviewModel.bytes(row.loaded?.storageSize))
            }
            .width(min: 95, ideal: 95)
            .alignment(.trailing)
            TableColumn(
                String(localized: "common.indexes", defaultValue: "Indexes"), sortUsing: Self.comparator(.indexes)
            ) { row in
                number(row, DatabaseOverviewModel.number(row.loaded?.indexes))
            }
            .width(min: 60, ideal: 60)
            .alignment(.trailing)
            TableColumn(
                String(localized: "connectionOverview.indexSize", defaultValue: "Index Size"),
                sortUsing: Self.comparator(.indexSize)
            ) { row in
                number(row, DatabaseOverviewModel.bytes(row.loaded?.indexSize))
            }
            .width(min: 80, ideal: 90)
            .alignment(.trailing)
        }
        .contextMenu(forSelectionType: String.self) { names in
            DatabaseMenu(names: names, open: open)
        } primaryAction: { names in
            if let name = names.first { open(name) }
        }
        .accessibilityIdentifier(AXID.Overview.databases)
    }

    private func number(_ row: Row, _ text: String) -> OverviewNumber {
        switch row.stats {
        case .pending: OverviewNumber(state: .pending)
        case .failed(let problem): OverviewNumber(state: .failed(problem))
        // Only a refusal leaves a database without statistics (QA F-M4-8: system databases were dashed unexplained).
        case .notApplicable:
            OverviewNumber(
                state: .notApplicable,
                reason: String(
                    localized: "connectionOverview.statsRefused",
                    defaultValue: "Tallhorn isn't allowed to read this database's statistics."))
        case .loaded: OverviewNumber(state: .loaded(text))
        }
    }

    /// "3 collections and 1 view", as the database's own overview counts them.
    static func collectionsHelp(_ row: Row) -> String {
        guard let collections = row.listedCollections, let views = row.listedViews, views > 0 else { return "" }
        return String(
            AttributedString(
                localized: "connectionOverview.collectionsAndViews",
                defaultValue: "^[\(collections) collection](inflect: true) and ^[\(views) view](inflect: true)"
            ).characters)
    }

    // MARK: Sorting

    /// The table's sort order follows the model; the key paths only identify the column clicked.
    var sortOrder: Binding<[KeyPathComparator<Row>]> {
        Binding(
            get: { [Self.comparator(model.sort.column, ascending: model.sort.ascending)] },
            set: { order in
                guard let first = order.first,
                    let column = Column.allCases.first(where: { Self.keyPath(for: $0) == first.keyPath })
                else { return }
                model.sort(by: column, ascending: first.order == .forward)
            })
    }

    static func comparator(_ column: Column, ascending: Bool? = nil) -> KeyPathComparator<Row> {
        let forward = ascending ?? column.sortsAscendingFirst
        return KeyPathComparator(keyPath(for: column), order: forward ? .forward : .reverse)
    }

    static func keyPath(for column: Column) -> any KeyPath<Row, String> & Sendable {
        switch column {
        case .name: \.id
        case .sizeOnDisk: \.sortSizeOnDisk
        case .collections: \.sortCollections
        case .documents: \.sortDocuments
        case .dataSize: \.sortDataSize
        case .storageSize: \.sortStorageSize
        case .indexes: \.sortIndexes
        case .indexSize: \.sortIndexSize
        }
    }
}

/// Distinct key paths per column for `KeyPathComparator`; the model does the sorting.
extension ConnectionOverviewModel.Row {
    nonisolated fileprivate var sortSizeOnDisk: String { "sizeOnDisk" }
    nonisolated fileprivate var sortCollections: String { "collections" }
    nonisolated fileprivate var sortDocuments: String { "documents" }
    nonisolated fileprivate var sortDataSize: String { "dataSize" }
    nonisolated fileprivate var sortStorageSize: String { "storageSize" }
    nonisolated fileprivate var sortIndexes: String { "indexes" }
    nonisolated fileprivate var sortIndexSize: String { "indexSize" }
}

/// The right-click menu for databases: open one, copy names.
struct DatabaseMenu: View {
    let names: Set<String>
    let open: (String) -> Void
    var pasteboard = NSPasteboard.general

    var body: some View {
        if let name = names.sorted().first {
            if names.count == 1 {
                Button(String(localized: "connectionOverview.open", defaultValue: "Open")) { open(name) }
                Divider()
            }
            Button(
                names.count == 1
                    ? String(localized: "connectionOverview.copyName", defaultValue: "Copy Name")
                    : String(localized: "connectionOverview.copyNames", defaultValue: "Copy Names")
            ) {
                copyNames()
            }
        }
    }

    func copyNames() {
        pasteboard.clearContents()
        pasteboard.setString(names.sorted().joined(separator: "\n"), forType: .string)
    }
}
