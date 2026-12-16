import BSONCore
import BisonAXID
import BisonDomain
import BisonFeatures
import SuiteDesign
import SuiteEditor
import SwiftUI

/// The query bar (QRY-01…03): Filter on top; Project, Sort, Collation, Limit and Skip under "Options".
struct QueryBar: View {
    @Bindable var model: DocumentsModel
    var history: QueryHistoryModel?
    @AppStorage(PreferenceKey.dataFontSize) private var dataFontPoints: Double = Double(DataFontSize.default.points)
    @AppStorage(PreferenceKey.autocomplete) private var autocomplete = true
    @State private var showsOptions = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(alignment: .center, spacing: Spacing.s) {
                fieldLabel(.filter)
                field(.filter, placeholder: "{ field: 'value' }")
                Button(
                    showsOptions
                        ? String(localized: "queryBar.fewerOptions", defaultValue: "Fewer Options")
                        : String(localized: "common.options", defaultValue: "Options")
                ) {
                    withAnimation(.smooth(duration: 0.2)) { showsOptions.toggle() }
                }
                .buttonStyle(.borderless)
                .help(
                    String(
                        localized: "queryBar.projectSortCollationLimit",
                        defaultValue: "Project, Sort, Collation, Limit and Skip")
                )
                .accessibilityIdentifier(AXID.Query.options)
                if let history {
                    Button(String(localized: "queryBar.history", defaultValue: "History"), systemImage: "clock") {
                        model.showsHistory.toggle()
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help(String(localized: "queryBar.queryHistory", defaultValue: "Query History"))
                    .accessibilityIdentifier(AXID.History.button)
                    .popover(isPresented: $model.showsHistory, arrowEdge: .bottom) {
                        QueryHistoryView(model: history) { entry in
                            model.showsHistory = false
                            Task { await model.run(entry) }
                        }
                    }
                }
                if model.hasUnrunChanges {
                    // The results below came from another query (QA F-M4-5): an edit, or text kept with the collection.
                    Text(String(localized: "queryBar.notRun", defaultValue: "Not Run"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, Spacing.xs)
                        .background(.quaternary, in: .capsule)
                        .help(
                            String(
                                localized: "queryBar.notRunHelp",
                                defaultValue:
                                    "The results below are from the query before these changes. Run it (⌘↩) to update them."
                            )
                        )
                        .accessibilityIdentifier(AXID.Query.notRun)
                }
                Button(String(localized: "common.run", defaultValue: "Run"), systemImage: "play.fill") {
                    Task { await model.run() }
                }
                .help(String(localized: "queryBar.runQuery", defaultValue: "Run Query (⌘↩)"))
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityIdentifier(AXID.Query.run)
            }
            if showsOptions {
                Grid(alignment: .leading, horizontalSpacing: Spacing.s, verticalSpacing: Spacing.s) {
                    GridRow {
                        fieldLabel(.projection)
                        field(.projection, placeholder: "{ field: 1 }")
                        fieldLabel(.sort)
                        field(.sort, placeholder: "{ field: -1 }")
                    }
                    GridRow {
                        fieldLabel(.collation)
                        field(.collation, placeholder: "{ locale: 'en' }")
                        fieldLabel(.limit)
                        HStack(spacing: Spacing.s) {
                            field(.limit, placeholder: "0", maxLines: 1).frame(width: 90)
                            fieldLabel(.skip)
                            field(.skip, placeholder: "0", maxLines: 1).frame(width: 90)
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
            if let error = model.fieldErrors.first {
                Label(model.errorDescription(error), systemImage: "exclamationmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier(AXID.Query.error)
            }
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, Spacing.s)
        .onAppear { showsOptions = showsOptions || hasOptionText }
        .task(id: model.namespace) { await model.loadSchemaIfNeeded() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "common.query", defaultValue: "Query"))
    }

    private var hasOptionText: Bool {
        [QueryField.projection, .sort, .collation, .limit, .skip].contains { !model.draft[$0].isEmpty }
    }

    private func fieldLabel(_ field: QueryField) -> some View {
        Text(field.title)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(minWidth: 58, alignment: .trailing)
    }

    private func field(_ field: QueryField, placeholder: String, maxLines: Int = 4) -> some View {
        CodeField(
            text: $model.draft[field], placeholder: placeholder, fontSize: DataFontSize(CGFloat(dataFontPoints)),
            maxLines: maxLines, highlight: Self.highlight,
            error: model.error(for: field).map { ($0.range, $0.message) },
            completions: field.isDocument && autocomplete
                ? { text, cursor in
                    model.suggestions(for: field, text: text, cursor: cursor).map(Self.suggestion)
                } : nil,
            onSubmit: { Task { await model.run() } },
            // Tab goes on to the next field, as in a text field (QA F-M16-1: it typed a tab character).
            tabMovesFocus: true, focusRequest: field == .filter ? model.filterFocusRequest : 0,
            accessibilityLabel: field.title, accessibilityIdentifier: AXID.Query.field(field.rawValue))
    }

    /// Past this many UTF-16 units a text isn't colored: the editor re-tokenizes all of it on every keystroke, and a
    /// document of several megabytes would make typing lag.
    static let highlightLimit = 200_000

    /// `highlight(_:)`, for editors that may hold whole documents: plain text past `highlightLimit`.
    static func highlightUpToLimit(_ text: String) -> [SyntaxToken] {
        text.utf16.count > highlightLimit ? [] : highlight(text)
    }

    static func highlight(_ text: String) -> [SyntaxToken] {
        ShellLexer.tokens(in: text).map { token in
            let role: SyntaxRole =
                switch token.kind {
                case .punctuation: .punctuation
                case .key: .key
                case .operatorKey: .operatorKey
                case .string: .string
                case .number: .number
                case .keyword: .keyword
                case .function: .function
                case .identifier: .plain
                case .regex: .regex
                case .comment: .comment
                case .invalid: .invalid
                }
            return SyntaxToken(range: token.range, role: role)
        }
    }

    static func suggestion(_ item: CompletionItem) -> CompletionSuggestion {
        let symbol: String =
            switch item.kind {
            case .field: "list.bullet.indent"
            case .operator: "dollarsign"
            case .constructor: "function"
            case .value: "textformat.abc"
            case .keyword: "textformat"
            }
        return CompletionSuggestion(
            label: item.label, insertText: item.insertText, detail: item.detail, symbolName: symbol,
            replacementRange: item.replacementRange)
    }
}
