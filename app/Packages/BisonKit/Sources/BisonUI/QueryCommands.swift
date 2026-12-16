import BisonDriver
import BisonFeatures
import SwiftUI

/// What the Query menu's Run, Cancel and Go to commands do in the pane on screen (a collection's Documents or
/// Aggregation, the Query Builder). Published with `focusedSceneValue`, so the menu works wherever focus is in the
/// window, the sidebar included (QA F-M5-2, F-M16-1).
struct QueryPaneCommands {
    var runTitle: String
    var isRunning: Bool
    var run: @MainActor () -> Void
    var cancel: @MainActor () -> Void
    var goToQuery: @MainActor () -> Void
    var goToResults: @MainActor () -> Void
}

extension FocusedValues {
    @Entry var queryPane: QueryPaneCommands?
    /// The Documents section on screen, for the commands only it has (count, paging, insert, export…).
    @Entry var documentsPane: DocumentsModel?
}

/// The Query menu (UI-04): every command of the query bar and the documents' status bar, with its shortcut. Menu items
/// are text only.
struct QueryCommands: View {
    let workspace: WorkspaceModel
    /// The pane and documents to act on instead of the focused ones (tests).
    var paneOverride: QueryPaneCommands?
    var documentsOverride: DocumentsModel?
    @FocusedValue(\.queryPane) private var focusedPane
    @FocusedValue(\.documentsPane) private var focusedDocuments

    private var pane: QueryPaneCommands? { paneOverride ?? focusedPane }
    private var documents: DocumentsModel? { documentsOverride ?? focusedDocuments }

    var body: some View {
        Button(pane?.runTitle ?? String(localized: "queryCommands.runQuery", defaultValue: "Run Query")) {
            pane?.run()
        }
        .keyboardShortcut(.return)
        .disabled(pane == nil)
        Button(String(localized: "queryCommands.cancel", defaultValue: "Cancel")) { pane?.cancel() }
            .keyboardShortcut(".")
            .disabled(pane?.isRunning != true)
        Divider()
        Button(String(localized: "queryCommands.goToQuery", defaultValue: "Go to Query")) { pane?.goToQuery() }
            .keyboardShortcut("l")
            .disabled(pane == nil)
        Button(String(localized: "queryCommands.goToResults", defaultValue: "Go to Results")) { pane?.goToResults() }
            .keyboardShortcut("l", modifiers: [.command, .option])
            .disabled(pane == nil)
        Button(String(localized: "queryCommands.goToSidebar", defaultValue: "Go to Sidebar")) {
            workspace.focusSidebar()
        }
        .keyboardShortcut("l", modifiers: [.command, .shift])
        Divider()
        documentCommands
    }

    @ViewBuilder private var documentCommands: some View {
        Button(String(localized: "queryCommands.countDocuments", defaultValue: "Count Documents")) {
            Task { await documents?.count() }
        }
        .disabled(documents.map { $0.applied.filter.isEmpty || $0.matchCount.isLoading } ?? true)
        Button(String(localized: "queryCommands.previousPage", defaultValue: "Previous Page")) {
            Task { await documents?.previousPage() }
        }
        .keyboardShortcut("[")
        .disabled(documents?.canGoToPreviousPage != true)
        Button(String(localized: "queryCommands.nextPage", defaultValue: "Next Page")) {
            Task { await documents?.nextPage() }
        }
        .keyboardShortcut("]")
        .disabled(documents?.canGoToNextPage != true)
        Divider()
        Button(String(localized: "queryCommands.insertDocument", defaultValue: "Insert Document…")) {
            documents?.insertDocument(fromTemplate: true)
        }
        .keyboardShortcut("i", modifiers: [.command, .shift])
        .disabled(documents == nil || documents?.isView == true)  // a view's documents can't be inserted
        Button(String(localized: "queryCommands.explain", defaultValue: "Explain…")) {
            Task { await documents?.explainApplied() }
        }
        .disabled(documents == nil)
        Button(String(localized: "queryCommands.export", defaultValue: "Export…")) { documents?.beginExport() }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(documents == nil)
        Menu(String(localized: "queryCommands.copyAs", defaultValue: "Copy As")) {
            ForEach(DocumentCopyFormat.allCases, id: \.self) { format in
                Button(format.title) {
                    guard let documents else { return }
                    Clipboard.copy(documents.copyText(for: documents.selection, as: format))
                }
            }
        }
        .disabled(documents.map { $0.selection.isEmpty || $0.viewMode != .table } ?? true)
        Divider()
        ForEach(Array(DocumentsViewMode.allCases.enumerated()), id: \.element) { index, mode in
            Toggle(
                String(localized: "queryCommands.showAs", defaultValue: "Show as \(mode.title)"),
                isOn: Binding(
                    get: { documents?.viewMode == mode }, set: { if $0 { documents?.viewMode = mode } })
            )
            .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
            .disabled(documents == nil)
        }
        Divider()
        Button(String(localized: "queryCommands.queryHistory", defaultValue: "Query History…")) {
            documents?.showsHistory = true
        }
        .keyboardShortcut("y")
        .disabled(documents == nil)
    }
}
