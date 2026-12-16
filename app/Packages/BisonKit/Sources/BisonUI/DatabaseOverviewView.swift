import AppKit
import BisonAXID
import BisonDomain
import BisonFeatures
import SuiteCore
import SuiteDesign
import SuiteUI
import SwiftUI

/// A database's collections with their sizes, counts and properties (UI-08), shown when a database is selected.
struct DatabaseOverviewView: View {
    @Bindable var model: DatabaseOverviewModel
    /// Raised to focus the filter field (Tab from the sidebar).
    var focusRequest = 0
    /// Opens a collection, optionally in a given section.
    var open: (String, CollectionSection?) -> Void = { _, _ in }
    @State private var selection: Set<String> = []

    typealias Row = DatabaseOverviewModel.Row

    var body: some View {
        VStack(spacing: 0) {
            if showsHeader {
                header
                if let problem = model.statsProblem {
                    StatsUnavailableBanner(
                        problem: problem,
                        message: String(
                            localized: "databaseOverview.sizesArentAvailableThis",
                            defaultValue: "Sizes aren't available: this user can't read collection statistics."))
                }
                Divider()
            }
            // Fill the pane so the header stays at the top whatever the content's size.
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Refresh bumps the generation: this task (the only one loading) restarts, and leaving cancels it.
        .task(id: model.loadGeneration) { await model.load() }
        .accessibilityContainer(AXID.Detail.database, label: model.database)
    }

    private var header: some View {
        OverviewHeader(
            title: model.title(),
            placeholder: String(
                localized: "databaseOverview.collectionCountPlaceholder", defaultValue: "00 collections"),
            subtitle: model.subtitle(),
            isReading: model.pendingCount > 0 && model.collections.value != nil,
            filter: $model.filterText,
            filterLabel: String(localized: "databaseOverview.filterCollections", defaultValue: "Filter collections"),
            refreshHelp: String(
                localized: "databaseOverview.reloadCollectionsAndStatistics",
                defaultValue: "Reload collections and statistics"),
            focusRequest: focusRequest
        ) { model.refresh() }
    }

    /// Only a list needs a count, a filter and Refresh: empty and failed states carry their own action.
    private var showsHeader: Bool {
        if let rows = model.collections.value { return !rows.isEmpty }
        return model.collections.problem == nil
    }

    @ViewBuilder private var content: some View {
        switch model.collections {
        case .failed(let problem):
            OverviewProblem(problem: problem) { model.refresh() }
        case .idle, .loading:
            DelayedProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded(let rows) where rows.isEmpty:
            ContentUnavailableView {
                Label(
                    String(localized: "databaseOverview.noCollections", defaultValue: "No Collections"),
                    systemImage: "tablecells")
            } description: {
                Text(
                    String(
                        localized: "databaseOverview.hasNoCollectionsYet",
                        defaultValue: "“\(model.database)” has no collections yet."))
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
                } icon: {
                    Image(systemName: row.info.kind.symbolName).foregroundStyle(.secondary)
                        .frame(width: Spacing.l + Spacing.xxs)
                }
                .lineLimit(1)
                .truncationMode(.middle)
                .help(row.info.kind.help(name: row.info.name))
            }
            // Ideals that, with the ~17 pt the table adds around each column, fit the detail column of the default
            // window (`overviewColumnsFit`) with no header cut off ("Avg. Docu…"); minimums no narrower than their
            // headers. Narrower than that, the table scrolls sideways rather than cut a header.
            .width(min: 100, ideal: 150)
            TableColumn(
                String(localized: "common.documents", defaultValue: "Documents"), sortUsing: Self.comparator(.documents)
            ) { row in
                StatText(row: row, text: DatabaseOverviewModel.number(row.documentCount))
            }
            .width(min: 80, ideal: 85)
            .alignment(.trailing)
            TableColumn(
                String(localized: "databaseOverview.dataSize", defaultValue: "Data Size"),
                sortUsing: Self.comparator(.dataSize)
            ) { row in
                StatText(row: row, text: DatabaseOverviewModel.bytes(row.loaded?.dataSize))
                    .help(
                        String(
                            localized: "databaseOverview.uncompressedSizeOfThe",
                            defaultValue: "Uncompressed size of the documents."))
            }
            .width(min: 75, ideal: 80)
            .alignment(.trailing)
            TableColumn(
                String(localized: "databaseOverview.storageSize", defaultValue: "Storage Size"),
                sortUsing: Self.comparator(.storageSize)
            ) { row in
                StatText(row: row, text: DatabaseOverviewModel.bytes(row.loaded?.storageSize))
                    .help(DatabaseOverviewModel.storageHelp(row.loaded))
            }
            .width(min: 95, ideal: 95)
            .alignment(.trailing)
            TableColumn(
                String(localized: "databaseOverview.avgDocument", defaultValue: "Avg. Document"),
                sortUsing: Self.comparator(.averageSize)
            ) { row in
                StatText(row: row, text: DatabaseOverviewModel.bytes(row.averageDocumentSize))
            }
            .width(min: 110, ideal: 110)
            .alignment(.trailing)
            TableColumn(
                String(localized: "common.indexes", defaultValue: "Indexes"), sortUsing: Self.comparator(.indexes)
            ) { row in
                StatText(row: row, text: DatabaseOverviewModel.number(row.loaded?.indexCount))
            }
            .width(min: 60, ideal: 60)
            .alignment(.trailing)
            TableColumn(
                String(localized: "databaseOverview.indexSize", defaultValue: "Index Size"),
                sortUsing: Self.comparator(.indexSize)
            ) { row in
                StatText(row: row, text: DatabaseOverviewModel.bytes(row.loaded?.indexSize))
            }
            .width(min: 80, ideal: 80)
            .alignment(.trailing)
            TableColumn(
                String(localized: "databaseOverview.properties", defaultValue: "Properties"),
                sortUsing: Self.comparator(.properties)
            ) { row in
                PropertyBadges(badges: row.badges)
            }
            .width(min: 90, ideal: 120)
        }
        .contextMenu(forSelectionType: String.self) { names in
            OverviewMenu(model: model, names: names, open: open)
        } primaryAction: { names in
            if let name = names.first { open(name, nil) }
        }
        .accessibilityIdentifier(AXID.Overview.table)
    }

    // MARK: Sorting

    /// The table's sort order follows the model; the key paths only identify the column clicked.
    var sortOrder: Binding<[KeyPathComparator<Row>]> {
        Binding(
            get: { [Self.comparator(model.sort.column, ascending: model.sort.ascending)] },
            set: { order in
                guard let first = order.first,
                    let column = DatabaseOverviewModel.Column.allCases.first(where: {
                        Self.keyPath(for: $0) == first.keyPath
                    })
                else { return }
                model.sort(by: column, ascending: first.order == .forward)
            })
    }

    static func comparator(_ column: DatabaseOverviewModel.Column, ascending: Bool? = nil)
        -> KeyPathComparator<Row>
    {
        let forward = ascending ?? column.sortsAscendingFirst
        return KeyPathComparator(Self.keyPath(for: column), order: forward ? .forward : .reverse)
    }

    static func keyPath(for column: DatabaseOverviewModel.Column) -> any KeyPath<Row, String> & Sendable {
        switch column {
        case .name: \.sortName
        case .documents: \.sortDocuments
        case .dataSize: \.sortDataSize
        case .storageSize: \.sortStorageSize
        case .averageSize: \.sortAverageSize
        case .indexes: \.sortIndexes
        case .indexSize: \.sortIndexSize
        case .properties: \.sortProperties
        }
    }
}

/// Distinct key paths per column for `KeyPathComparator`. The model does the actual sorting, so the values only
/// need to exist.
extension DatabaseOverviewModel.Row {
    nonisolated fileprivate var sortName: String { info.name }
    nonisolated fileprivate var sortDocuments: String { "documents" }
    nonisolated fileprivate var sortDataSize: String { "dataSize" }
    nonisolated fileprivate var sortStorageSize: String { "storageSize" }
    nonisolated fileprivate var sortAverageSize: String { "averageSize" }
    nonisolated fileprivate var sortIndexes: String { "indexes" }
    nonisolated fileprivate var sortIndexSize: String { "indexSize" }
    nonisolated fileprivate var sortProperties: String { "properties" }
}

/// A number cell: a placeholder of the same shape while the statistics are on their way.
private struct StatText: View {
    let row: DatabaseOverviewModel.Row
    let text: String

    var body: some View {
        switch row.stats {
        case .pending: OverviewNumber(state: .pending)
        case .failed(let problem): OverviewNumber(state: .failed(problem))
        case .notApplicable, .loaded: OverviewNumber(state: state, reason: reason)
        }
    }

    private var state: OverviewNumber.State { row.stats == .notApplicable ? .notApplicable : .loaded(text) }

    /// Why a dash shows instead of a number.
    private var reason: String {
        switch row.info.kind {
        case .view:
            String(localized: "databaseOverview.viewHasNoStats", defaultValue: "Views have no statistics of their own.")
        case .timeseries where row.stats != .notApplicable:
            String(
                localized: "databaseOverview.timeSeriesBuckets",
                defaultValue:
                    "Time-series collections store measurements in buckets, so their documents aren't counted.")
        default:
            String(
                localized: "databaseOverview.statsRefused",
                defaultValue: "Tallhorn isn't allowed to read this collection's statistics.")
        }
    }
}

/// Small labels for a collection's options, each explained in its tooltip.
struct PropertyBadges: View {
    let badges: [CollectionBadge]

    var body: some View {
        HStack(spacing: Spacing.xs) {
            ForEach(badges, id: \.self) { badge in
                Text(badge.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, Spacing.xs + Spacing.xxs)
                    .padding(.vertical, 1)
                    .background(.quaternary.opacity(0.6), in: Capsule())
                    .help(badge.detail)
                    .accessibilityLabel(badge.title + ", " + badge.detail)
            }
        }
    }
}

/// The right-click menu: open the collection in a section, copy names, refresh its numbers.
struct OverviewMenu: View {
    let model: DatabaseOverviewModel
    let names: Set<String>
    let open: (String, CollectionSection?) -> Void
    var pasteboard = NSPasteboard.general

    var body: some View {
        if let name = names.sorted().first {
            if names.count == 1 {
                Button(String(localized: "databaseOverview.open", defaultValue: "Open")) { open(name, nil) }
                Divider()
                ForEach(CollectionSection.allCases, id: \.self) { section in
                    Button(String(localized: "databaseOverview.openSection", defaultValue: "Open \(section.title)")) {
                        open(name, section)
                    }
                }
                Divider()
            }
            Button(
                names.count == 1
                    ? String(localized: "databaseOverview.copyName", defaultValue: "Copy Name")
                    : String(localized: "databaseOverview.copyNames", defaultValue: "Copy Names")
            ) {
                copyNames()
            }
            Button(
                String(localized: "databaseOverview.refreshStatistics", defaultValue: "Refresh Statistics"),
                action: refreshStats)
        }
    }

    func copyNames() {
        pasteboard.clearContents()
        pasteboard.setString(names.sorted().joined(separator: "\n"), forType: .string)
    }

    /// The overview's own task reads them, so leaving the overview stops it.
    func refreshStats() {
        model.refreshStats(of: names.sorted())
    }
}
