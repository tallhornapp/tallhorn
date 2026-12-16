import BisonAXID
import BisonScript
import SuiteDesign
import SuiteUI
import SwiftUI

/// The Query Builder's console (QRY-10): what a run printed, each database call, and errors, newest at the bottom.
struct ConsoleView: View {
    let entries: [ConsoleEntry]
    let fontSize: DataFontSize
    let isRunning: Bool

    var body: some View {
        if entries.isEmpty {
            // Cleared, or a run that hasn't printed yet: no message, just the console's background.
            ZStack {
                Color(nsColor: .textBackgroundColor)
                if isRunning { ProgressView().controlSize(.small) }
            }
            .accessibilityIdentifier(AXID.QueryBuilder.console)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Spacing.xxs) {
                        ForEach(entries) { entry in
                            ConsoleLine(entry: entry, fontSize: fontSize).id(entry.id)
                        }
                    }
                    .padding(.horizontal, Spacing.m)
                    .padding(.vertical, Spacing.s)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(Color(nsColor: .textBackgroundColor))
                .onChange(of: entries.last?.id) { _, last in
                    if let last { proxy.scrollTo(last, anchor: .bottom) }
                }
                .onAppear { if let last = entries.last?.id { proxy.scrollTo(last, anchor: .bottom) } }
            }
            .accessibilityIdentifier(AXID.QueryBuilder.console)
        }
    }
}

/// One console line: output in the text color, Bison's notes dimmed, warnings and errors marked.
struct ConsoleLine: View {
    let entry: ConsoleEntry
    let fontSize: DataFontSize

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            if let symbol {
                Image(systemName: symbol).foregroundStyle(color).font(.caption).accessibilityHidden(true)
            }
            // Each line is its own text element, so VoiceOver and the Accessibility tree read it; selectable per line.
            Text(entry.text)
                .font(Typography.data(fontSize))
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .readAsText(accessibilityPrefix + entry.text)
        }
    }

    var symbol: String? {
        switch entry.kind {
        case .output: nil
        case .info: "info.circle"
        case .call: "chevron.right"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    var color: Color {
        switch entry.kind {
        case .output: .primary
        case .info, .call: .secondary
        case .warning: .orange
        case .error: .red
        }
    }

    var accessibilityPrefix: String {
        switch entry.kind {
        case .output, .info, .call: ""
        case .warning: String(localized: "consoleView.warning", defaultValue: "Warning: ")
        case .error: String(localized: "consoleView.error", defaultValue: "Error: ")
        }
    }
}
