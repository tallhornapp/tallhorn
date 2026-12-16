import BisonAXID
import BisonDomain
import BisonFeatures
import SuiteDesign
import SwiftUI

/// The query history popover (QRY-04): search, pin, delete, and run an earlier query again.
struct QueryHistoryView: View {
    @Bindable var model: QueryHistoryModel
    let onRun: (QueryHistoryEntry) -> Void
    @FocusState private var isListFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            SearchField(
                text: $model.searchText,
                clearLabel: String(localized: "connectionEditorSheet.clear", defaultValue: "Clear")
            ) {
                TextField(
                    String(localized: "queryHistory.searchHistory", defaultValue: "Search History"),
                    text: $model.searchText
                )
                // ↓ goes on to the results, as in Spotlight (QA F-M6-4: only Tab did).
                .onKeyPress(.downArrow) {
                    guard model.selectFirstIfNone() else { return .ignored }
                    isListFocused = true
                    return .handled
                }
                .accessibilityIdentifier(AXID.History.search)
            }
            .padding(Spacing.s)
            Divider()
            list
            if let problem = model.actionProblem {
                Text(problem.title).font(.callout).foregroundStyle(.red).padding(Spacing.s)
            }
        }
        .frame(width: 440, height: 360)
        .task { await model.loadIfNeeded() }
        .accessibilityContainer(
            AXID.History.panel, label: String(localized: "queryHistory.queryHistory", defaultValue: "Query History"))
    }

    @ViewBuilder private var list: some View {
        let entries = model.entries.value ?? []
        if entries.isEmpty {
            ContentUnavailableView(
                model.hasNoSearchResults
                    ? String(localized: "queryHistory.noMatches", defaultValue: "No Matches")
                    : String(localized: "queryHistory.noHistoryYet", defaultValue: "No History Yet"),
                systemImage: "clock",
                description: Text(
                    model.hasNoSearchResults
                        ? String(
                            localized: "queryHistory.noEarlierQueryContains",
                            defaultValue: "No earlier query contains these words.")
                        : String(
                            localized: "queryHistory.queriesYouRunOn",
                            defaultValue: "Queries you run on this collection appear here."))
            )
            .frame(maxHeight: .infinity)
        } else {
            List(entries, selection: $model.selection) { entry in
                HistoryRow(entry: entry)
                    .contextMenu {
                        Button(String(localized: "common.run", defaultValue: "Run")) { onRun(entry) }
                        Button(
                            entry.isPinned
                                ? String(localized: "queryHistory.unpin", defaultValue: "Unpin")
                                : String(localized: "queryHistory.pin", defaultValue: "Pin")
                        ) {
                            Task { await model.togglePinned(entry.id) }
                        }
                        Divider()
                        Button(String(localized: "common.delete", defaultValue: "Delete"), role: .destructive) {
                            Task { await model.delete(entry.id) }
                        }
                    }
                    .accessibilityIdentifier(AXID.History.entry(entry.filter))
            }
            .listStyle(.inset)
            .focused($isListFocused)
            .contextMenu(forSelectionType: QueryHistoryEntry.ID.self) { _ in
            } primaryAction: { ids in
                if let id = ids.first, let entry = entries.first(where: { $0.id == id }) { onRun(entry) }
            }
        }
    }
}

struct HistoryRow: View {
    let entry: QueryHistoryEntry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            Image(systemName: entry.isPinned ? "pin.fill" : "clock")
                .foregroundStyle(entry.isPinned ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .accessibilityLabel(
                    entry.isPinned ? String(localized: "queryHistory.pinned", defaultValue: "Pinned") : "")
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(summary)
                    .font(Typography.data())
                    .lineLimit(2)
                    .truncationMode(.tail)
                HStack(spacing: Spacing.xs) {
                    Text(entry.executedAt, format: .relative(presentation: .named))
                    if let count = entry.resultCount {
                        Text(
                            String(
                                AttributedString(
                                    localized: "queryHistory.docs",
                                    defaultValue: "· ^[\(count) document](inflect: true)"
                                ).characters))
                    } else {
                        // Cancelled, stopped by its time limit, or refused by the server: kept to fix and run again.
                        Text(String(localized: "queryHistory.didntFinish", defaultValue: "· Didn't finish"))
                    }
                    if let duration = entry.duration { Text("· " + DocumentsView.format(duration)) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, Spacing.xxs)
    }

    private var summary: String { Self.summary(of: entry) }

    /// The query on one line: the filter, then each option the query bar labels (Sort, Project, Limit, Skip).
    static func summary(of entry: QueryHistoryEntry) -> String {
        let sort = entry.sort
        let projection = entry.projection
        let limit = entry.limit
        let skip = entry.skip
        let parts = [
            entry.filter.isEmpty ? "{}" : entry.filter,
            sort.isEmpty ? nil : String(localized: "queryHistory.sortPart", defaultValue: "sort \(sort)"),
            projection.isEmpty
                ? nil : String(localized: "queryHistory.projectPart", defaultValue: "project \(projection)"),
            limit.isEmpty ? nil : String(localized: "queryHistory.limitPart", defaultValue: "limit \(limit)"),
            skip.isEmpty ? nil : String(localized: "queryHistory.skipPart", defaultValue: "skip \(skip)"),
        ]
        return parts.compactMap { $0 }.joined(separator: "  ")
    }
}
