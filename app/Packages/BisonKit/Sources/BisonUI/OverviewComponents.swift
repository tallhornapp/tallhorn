import BisonAXID
import BisonFeatures
import SuiteCore
import SuiteDesign
import SuiteUI
import SwiftUI

/// The header of the connection and database overviews: a count as the title, totals as the subtitle, and the
/// filter and Refresh controls. Keeps its height while loading so nothing jumps.
struct OverviewHeader: View {
    let title: String
    /// Shown redacted until `title` arrives.
    let placeholder: String
    let subtitle: String
    let isReading: Bool
    @Binding var filter: String
    let filterLabel: String
    let refreshHelp: String
    /// Raise it to focus the filter field (Tab from the sidebar, QA F-M16-1); the value it appears with isn't one.
    var focusRequest = 0
    /// Asks the model for a new load; the overview's own task runs it, so leaving the overview stops it.
    let refresh: () -> Void
    @FocusState private var isFilterFocused: Bool

    var body: some View {
        HStack(alignment: .center, spacing: Spacing.m) {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(title.isEmpty ? placeholder : title)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                    .redacted(reason: title.isEmpty ? .placeholder : [])
                    .accessibilityAddTraits(.isHeader)
                // A blank line until the numbers arrive, so the header keeps its height.
                // Primary, not secondary: these totals are content, and secondary callout text measures about 3.9:1
                // on the window background, under the 4.5:1 the accessibility audit asks of text this size.
                Text(subtitle.isEmpty ? " " : subtitle)
                    .font(.callout)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(subtitle)
                    // The blank stand-in keeps the height; VoiceOver mustn't read it (QA F-M4-8).
                    .accessibilityHidden(subtitle.isEmpty)
                    .accessibilityIdentifier(AXID.Overview.summary)
            }
            .layoutPriority(1)
            Spacer(minLength: Spacing.s)
            if isReading {
                DelayedProgressView().help(
                    String(localized: "overviewComponents.readingStatistics", defaultValue: "Reading statistics…"))
            }
            SearchField(
                text: $filter, systemImage: "line.3.horizontal.decrease.circle",
                clearLabel: String(localized: "documents.clearFilter", defaultValue: "Clear Filter")
            ) {
                TextField(
                    String(localized: "overviewComponents.filter", defaultValue: "Filter"), text: $filter,
                    prompt: Text(String(localized: "overviewComponents.filter", defaultValue: "Filter"))
                )
                .focused($isFilterFocused)
                .accessibilityLabel(filterLabel)
                .accessibilityIdentifier(AXID.Overview.filter)
            }
            .frame(width: 180)
            .onChange(of: focusRequest) { isFilterFocused = true }
            Button(
                String(localized: "common.refresh", defaultValue: "Refresh"), systemImage: "arrow.clockwise",
                action: refresh
            )
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(refreshHelp)
            .accessibilityIdentifier(AXID.Overview.refresh)
        }
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.m)
    }
}

/// A list that couldn't load: the reason and Try Again.
struct OverviewProblem: View {
    let problem: Problem
    /// Asks the model for a new load (see `OverviewHeader.refresh`).
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(problem.title, systemImage: "exclamationmark.triangle")
        } description: {
            Text([problem.message, problem.recoverySuggestion].compactMap { $0 }.joined(separator: " "))
        } actions: {
            Button(String(localized: "common.tryAgain", defaultValue: "Try Again"), action: retry)
        }
    }
}

/// Explains why sizes are missing when the server refuses statistics.
struct StatsUnavailableBanner: View {
    let problem: Problem
    let message: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            Image(systemName: "lock").foregroundStyle(.secondary).accessibilityHidden(true)
            Text(message).font(.callout)
            Spacer(minLength: 0)
        }
        .help(problem.details ?? problem.message)
        .padding(.horizontal, Spacing.l)
        .padding(.bottom, Spacing.s)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(AXID.Overview.statsUnavailable)
    }
}

/// A number cell: a placeholder of the same shape while its statistics are on their way, a dash when unknown.
struct OverviewNumber: View {
    enum State {
        case pending
        case failed(Problem)
        case notApplicable
        case loaded(String)
    }
    let state: State
    /// Why there's a dash (a view has no statistics, the server refused them), as its tooltip.
    var reason: String? = nil

    var body: some View {
        switch state {
        case .pending:
            Text(verbatim: "0000").redacted(reason: .placeholder)
                .accessibilityLabel(String(localized: "overviewComponents.loading", defaultValue: "Loading"))
        case .failed(let problem):
            dash.foregroundStyle(.secondary).help(problem.title + " — " + problem.message)
        case .notApplicable:
            explained(dash.foregroundStyle(.tertiary))
        case .loaded(let text) where text == DatabaseOverviewModel.unknown:
            explained(dash.foregroundStyle(.tertiary))
        case .loaded(let text):
            Text(text).monospacedDigit()
        }
    }

    /// Every dash reads the same (QA F-M4-8: "–" in one place, "Not available" in another).
    private var dash: some View {
        Text(DatabaseOverviewModel.unknown)
            .accessibilityLabel(String(localized: "overviewComponents.notAvailable", defaultValue: "Not available"))
    }

    @ViewBuilder private func explained(_ view: some View) -> some View {
        if let reason { view.help(reason) } else { view }
    }
}
