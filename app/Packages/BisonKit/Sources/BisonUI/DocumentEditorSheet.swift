import BSONCore
import BisonAXID
import BisonDomain
import BisonFeatures
import SuiteCore
import SuiteDesign
import SuiteEditor
import SuiteUI
import SwiftUI

/// The document editor (EDT-01…03, EDT-08): a typed tree or raw Extended JSON, the changes that saving will write,
/// and Save (through the confirmation policy).
struct DocumentEditorSheet: View {
    @Bindable var editor: DocumentEditorModel
    let onClose: () -> Void
    /// Swaps in a fresh editor (after "Load Server Version").
    var onReplace: ((DocumentEditorModel) -> Void)?
    @AppStorage(PreferenceKey.dataFontSize) private var dataFontPoints: Double = Double(DataFontSize.default.points)

    private var fontSize: DataFontSize { DataFontSize(CGFloat(dataFontPoints)) }

    var body: some View {
        // Diffed once per render, for both the change list and the conflict toggle's explanation.
        let pending = editor.isInsert || editor.loading != .loaded ? nil : editor.pendingUpdate()
        VStack(alignment: .leading, spacing: Spacing.m) {
            header
            if editor.isLocked { lockBanner }
            if let conflict = editor.conflict { conflictBanner(conflict) }
            content.frame(minHeight: 300)
            changes(pending)
            footer(pending)
        }
        .padding(Spacing.windowMargin)
        .frame(minWidth: 720, idealWidth: 760, minHeight: 560)
        .task { await editor.loadIfNeeded() }
        // The confirmation appears on top of the editor. A sheet beside it would only show once the editor closed,
        // and confirming it then would write what the user had cancelled.
        .sheet(item: pendingWrite) { pending in
            ConfirmWriteSheet(
                pending: pending, onConfirm: { typed in Task { await editor.gate.confirm(pending.id, typed: typed) } },
                onCancel: { editor.gate.cancel() })
        }
        .accessibilityContainer(AXID.Editor.sheet, label: editor.title)
    }

    private var pendingWrite: Binding<PendingWrite?> {
        Binding(get: { editor.gate.pending }, set: { if $0 == nil { editor.gate.cancel() } })
    }

    private var header: some View {
        HStack(spacing: Spacing.m) {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(editor.title).font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Text(verbatim: editor.namespace.description).font(Typography.data()).foregroundStyle(.secondary)
            }
            Spacer()
            Picker(String(localized: "documentEditorSheet.dates", defaultValue: "Dates"), selection: utcBinding) {
                Text(String(localized: "documentEditorSheet.localTime", defaultValue: "Local Time")).tag(false)
                Text(String(localized: "documentEditorSheet.utc", defaultValue: "UTC")).tag(true)
            }
            .pickerStyle(.menu)
            .fixedSize()
            .help(
                String(
                    localized: "documentEditorSheet.showAndTypeDates",
                    defaultValue: "Show and type dates in local time or UTC. Values are always stored in UTC."))
            Picker(String(localized: "documentEditorSheet.mode", defaultValue: "Mode"), selection: rawBinding) {
                Text(String(localized: "documentEditorSheet.tree", defaultValue: "Tree")).tag(false)
                Text(String(localized: "documentEditorSheet.extendedJson", defaultValue: "Extended JSON")).tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .disabled(editor.loading != .loaded)
            .accessibilityIdentifier(AXID.Editor.mode)
        }
    }

    private var rawBinding: Binding<Bool> {
        Binding(get: { editor.isRawMode }, set: { editor.setRawMode($0) })
    }

    private var utcBinding: Binding<Bool> { editor.usesUTCBinding }

    /// An agent opened the document (SPEC §6.4): nothing can change until the user says so. A document that can't be
    /// saved at all (a view's, or one without an `_id`) says so instead, with no Unlock.
    private var lockBanner: some View {
        let message =
            editor.canUnlock
            ? String(
                localized: "documentEditorSheet.anAgentOpenedThis",
                defaultValue: "An agent opened this document. It's read-only until you unlock it.")
            : String(
                localized: "documentEditorSheet.readOnlyDocument",
                defaultValue: "This document is read-only: it comes from a view, or it has no _id to save it by.")
        return HStack(spacing: Spacing.s) {
            Image(systemName: "lock.fill").foregroundStyle(.secondary)
            Text(message).font(.callout)
            Spacer()
            if editor.canUnlock {
                Button(String(localized: "documentEditorSheet.unlock", defaultValue: "Unlock")) { editor.unlock() }
                    .help(
                        String(
                            localized: "documentEditorSheet.unlockToEdit",
                            defaultValue: "Edit this document and save it")
                    )
                    .accessibilityIdentifier(AXID.Editor.unlock)
            }
        }
        .padding(Spacing.s)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: Radius.field))
        .accessibilityContainer(AXID.Editor.locked, label: message)
    }

    @ViewBuilder private var content: some View {
        switch editor.loading {
        case .loading:
            DelayedProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityContainer(
                    AXID.Editor.loading,
                    label: String(
                        localized: "documentEditorSheet.readingTheWholeDocument",
                        defaultValue: "Reading the whole document"))
        case .gone:
            // Nothing to retry: the way on is to close the editor.
            unavailable(DocumentEditorModel.goneProblem, canRetry: false)
        case .failed(let problem):
            unavailable(problem, canRetry: true)
        case .loaded:
            if editor.isRawMode {
                rawEditor
            } else {
                EditorTree(editor: editor)
            }
        }
    }

    private func unavailable(_ problem: Problem, canRetry: Bool) -> some View {
        ContentUnavailableView {
            Label(problem.title, systemImage: "exclamationmark.triangle")
        } description: {
            Text([problem.message, problem.recoverySuggestion].compactMap { $0 }.joined(separator: " "))
        } actions: {
            if canRetry {
                Button(String(localized: "common.tryAgain", defaultValue: "Try Again")) {
                    Task { await editor.loadIfNeeded() }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityContainer(AXID.Editor.loading, label: problem.title)
    }

    private var rawEditor: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            // Colored like the query bar and the JSON view; never a SwiftUI TextEditor, which turns typed quotes and
            // dashes into typographic ones.
            CodeField(
                text: $editor.rawText, fontSize: fontSize, maxLines: 400, fillsHeight: true,
                highlight: QueryBar.highlightUpToLimit,
                error: editor.rawError.flatMap { message in
                    editor.rawErrorOffset.map { (range: $0..<($0 + 1), message: message) }
                },
                returnInsertsNewline: true, isEditable: !editor.isLocked,
                accessibilityLabel: String(
                    localized: "documentEditorSheet.extendedJson", defaultValue: "Extended JSON"),
                accessibilityIdentifier: AXID.Editor.raw
            )
            // All the room the sheet has, as the tree takes; otherwise it sits at its text's height in the middle.
            .frame(maxHeight: .infinity)
            if let error = editor.rawError {
                Label(error, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red).font(.callout)
            }
        }
    }

    @ViewBuilder private func changes(_ pending: Result<DocumentUpdate?, Problem>?) -> some View {
        switch pending {
        case .success(let update?)?:
            DiffList(update: update, checksOnlyChangedFields: editor.guardsOnlyChangedFields(update))
        case .success(nil)?:
            Text(String(localized: "documentEditorSheet.noChangesYet", defaultValue: "No changes yet.")).font(
                .callout
            ).foregroundStyle(.secondary)
        case .failure(let problem)? where editor.isRawMode && editor.rawError == problem.message:
            // Already said under the editor, next to the text it's about.
            EmptyView()
        case .failure(let problem)?:
            // The reason too: in raw mode it says where the Extended JSON stops parsing (QA F-M7-8).
            Label {
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text(problem.title).foregroundStyle(.orange)
                    Text(problem.message).foregroundStyle(.secondary).lineLimit(2).help(problem.message)
                }
            } icon: {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            .font(.callout)
        case nil:
            EmptyView()
        }
    }

    /// A replace is checked against the whole document, unless it's too large to carry that check.
    private func conflictGuardHelp(_ pending: Result<DocumentUpdate?, Problem>?) -> String {
        if case .success(let update?)? = pending, update.requiresReplace, !editor.guardsOnlyChangedFields(update) {
            return String(
                localized: "documentEditorSheet.onlySaveIfTheDocument",
                defaultValue: "Only save if the document still has the values you loaded.")
        }
        return String(
            localized: "documentEditorSheet.onlySaveIfThe",
            defaultValue: "Only save if the changed fields still have the values you loaded.")
    }

    private func conflictBanner(_ conflict: DocumentEditorModel.ConflictState) -> some View {
        let message =
            conflict == .deleted
            ? String(
                localized: "documentEditorSheet.thisDocumentWasDeleted",
                defaultValue: "This document was deleted on the server. Your changes weren't saved.")
            : String(
                localized: "documentEditorSheet.thisDocumentChangedOn",
                defaultValue: "This document changed on the server. Your changes weren't saved.")
        return HStack {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            Text(message)
            Spacer()
            if case .changed = conflict {
                Button(String(localized: "documentEditorSheet.loadServerVersion", defaultValue: "Load Server Version"))
                {
                    if let fresh = editor.reloadFromServer() { onReplace?(fresh) }
                }
            }
        }
        .padding(Spacing.s)
        .background(.yellow.opacity(0.12), in: .rect(cornerRadius: Radius.field))
        .accessibilityContainer(AXID.Editor.conflict, label: message)
    }

    private func footer(_ pending: Result<DocumentUpdate?, Problem>?) -> some View {
        HStack {
            if !editor.isInsert {
                Toggle(
                    String(
                        localized: "documentEditorSheet.detectConflictingChanges",
                        defaultValue: "Detect conflicting changes"), isOn: $editor.usesConflictGuard
                )
                .toggleStyle(.checkbox)
                .help(conflictGuardHelp(pending))
            }
            if let problem = editor.gate.problem {
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Label(problem.title, systemImage: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                        .font(.callout)
                        .lineLimit(1)
                        .accessibilityIdentifier(AXID.Editor.problem)
                    // What exactly was refused: the failing validation rules, the duplicate value (QA 2026-11-16
                    // B6: only the tooltip said).
                    if !problem.message.isEmpty, problem.message != problem.title {
                        Text(problem.message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .accessibilityIdentifier(AXID.Editor.problemMessage)
                    }
                }
                .help([problem.message, problem.recoverySuggestion].compactMap { $0 }.joined(separator: " "))
            }
            Spacer()
            Button(String(localized: "common.cancel", defaultValue: "Cancel"), action: onClose)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier(AXID.Editor.cancel)
            Button(
                editor.isInsert
                    ? String(localized: "documentEditorSheet.insert", defaultValue: "Insert")
                    : String(localized: "common.save", defaultValue: "Save")
            ) {
                Task { await editor.save() }
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(!editor.hasChanges || editor.gate.isWriting || editor.isLocked)
            .accessibilityIdentifier(AXID.Editor.save)
        }
    }
}

extension DocumentEditorModel {
    /// The "Dates" choice: UTC, or the user's time zone.
    var usesUTCBinding: Binding<Bool> {
        Binding(
            get: { self.timeZone == .gmt },
            set: { self.setTimeZone($0 ? .gmt : .current) })
    }
}

/// Its one child at the child's ideal height, up to `maximum`: a scroll view inside hugs short content (a `maxHeight`
/// frame would take the whole maximum) and scrolls long content.
struct CappedHeight: Layout {
    let maximum: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let ideal = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? ideal.width, height: min(ideal.height, maximum))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// The changed paths, old → new (EDT-03 diff preview).
struct DiffList: View {
    let update: DocumentUpdate
    /// The document is too large for its replace to be checked against every field.
    var checksOnlyChangedFields = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text(heading).font(.callout.weight(.semibold))
            if checksOnlyChangedFields {
                Text(
                    String(
                        localized: "documentEditorSheet.tooLargeToCheck",
                        defaultValue:
                            "This document is too large to check every field for changes made meanwhile, so only the changed fields are checked."
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            // The changes as one block: it hugs a short list and scrolls a long one.
            CappedHeight(maximum: 110) {
                ScrollView { lines }
            }
            .padding(.horizontal, Spacing.m)
            .padding(.vertical, Spacing.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.fill.quaternary, in: .rect(cornerRadius: Radius.card))
        }
        .accessibilityContainer(AXID.Editor.changes, label: heading)
    }

    private var lines: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            ForEach(Array(update.changes.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                    Image(systemName: symbol(line.kind)).foregroundStyle(color(line.kind)).frame(width: 14)
                        .accessibilityLabel(kindLabel(line.kind))
                    // A reorder is of the top-level fields: it has no path ("" would read as a field named "").
                    if line.kind != .reordered {
                        Text(DisplayFormatter.key(line.path)).font(Typography.data().weight(.medium))
                    }
                    if let old = line.oldValue {
                        Text(old).font(Typography.data()).strikethrough().foregroundStyle(.secondary)
                    }
                    if let new = line.newValue { Text(new).font(Typography.data()) }
                }
                .lineLimit(1)
                .truncationMode(.tail)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var heading: String {
        update.replaceReason == .duplicateFields
            ? String(
                localized: "documentEditorSheet.savingReplacesDuplicates",
                defaultValue: "Saving replaces the whole document (it has fields with the same name):")
            : update.requiresReplace
                ? String(
                    localized: "documentEditorSheet.savingReplacesTheWhole",
                    defaultValue: "Saving replaces the whole document (field order changed):")
                : update.changes.count == 1
                    ? String(
                        localized: "documentEditorSheet.savingWrites1Change", defaultValue: "Saving writes 1 change:")
                    : String(
                        localized: "documentEditorSheet.savingWritesChanges",
                        defaultValue: "Saving writes \(update.changes.count) changes:")
    }

    private func symbol(_ kind: DiffLine.Kind) -> String {
        switch kind {
        case .added: "plus.circle.fill"
        case .removed: "minus.circle.fill"
        case .changed: "pencil.circle.fill"
        case .reordered: "arrow.up.arrow.down.circle.fill"
        }
    }

    /// What VoiceOver says for a change's symbol (QA F-M7-7: the symbol's name, and "Sort" for a reorder).
    private func kindLabel(_ kind: DiffLine.Kind) -> String {
        switch kind {
        case .added: String(localized: "documentEditorSheet.added", defaultValue: "Added")
        case .removed: String(localized: "documentEditorSheet.removed", defaultValue: "Removed")
        case .changed: String(localized: "documentEditorSheet.changed", defaultValue: "Changed")
        case .reordered: String(localized: "documentEditorSheet.reordered", defaultValue: "Reordered")
        }
    }

    private func color(_ kind: DiffLine.Kind) -> Color {
        switch kind {
        case .added: .green
        case .removed: .red
        case .changed: .orange
        case .reordered: .blue
        }
    }
}

/// The typed tree: key, type menu and value for every field, with add / move / delete (EDT-01).
private struct EditorTree: View {
    @Bindable var editor: DocumentEditorModel
    /// Objects and arrays showing their fields.
    @State private var expanded: Set<EditableDocument.NodeID> = []

    var body: some View {
        List {
            EditorRows(editor: editor, parent: nil, expanded: $expanded)
        }
        .listStyle(.bordered(alternatesRowBackgrounds: true))
        // On the list itself: after the inset it would also name the Add Field button.
        .accessibilityIdentifier(AXID.Editor.tree)
        // A footer inside the box: inset like the rows (its + lines up with their disclosure triangles), not drawn on
        // the box's edge.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                HStack {
                    Button(
                        String(localized: "documentEditorSheet.addField", defaultValue: "Add Field"),
                        systemImage: "plus"
                    ) {
                        try? editor.document.addField()
                    }
                    .disabled(editor.isLocked)
                    .accessibilityIdentifier(AXID.Editor.addField)
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(.horizontal, Spacing.s)
                .padding(.vertical, Spacing.xs + Spacing.xxs)
            }
            .background(Color(nsColor: .controlBackgroundColor))
            // Inside the list's 1-pt border, so the border still frames the footer.
            .padding([.horizontal, .bottom], 1)
        }
    }
}

private struct EditorRows: View {
    @Bindable var editor: DocumentEditorModel
    let parent: EditableDocument.NodeID?
    @Binding var expanded: Set<EditableDocument.NodeID>
    var depth = 0

    var body: some View {
        ForEach(editor.document.children(of: parent), id: \.self) { id in
            if let node = editor.document[id] {
                // Not a DisclosureGroup: its label becomes one control, so an object's or array's name field, type
                // menu and actions were a single button to VoiceOver (QA F-M7-3).
                HStack(spacing: Spacing.xxs) {
                    disclosure(id, node: node)
                    EditorRow(editor: editor, id: id)
                }
                .padding(.leading, CGFloat(depth) * Spacing.l)
                if node.type.isContainer, expanded.contains(id) {
                    EditorRows(editor: editor, parent: id, expanded: $expanded, depth: depth + 1)
                }
            }
        }
    }

    @ViewBuilder private func disclosure(_ id: EditableDocument.NodeID, node: EditableDocument.Node) -> some View {
        if node.type.isContainer {
            let isOpen = expanded.contains(id)
            let name = DisplayFormatter.key(editor.document.displayKey(of: id))
            Button {
                if isOpen { expanded.remove(id) } else { expanded.insert(id) }
            } label: {
                Image(systemName: "chevron.right")
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .frame(width: 12, height: 12)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel(
                isOpen
                    ? String(localized: "documentEditorSheet.collapseField", defaultValue: "Collapse “\(name)”")
                    : String(localized: "documentEditorSheet.expandField", defaultValue: "Expand “\(name)”")
            )
            .accessibilityIdentifier(AXID.Editor.disclosure)
        } else {
            Color.clear.frame(width: 12, height: 12).accessibilityHidden(true)
        }
    }
}

/// One field. Text typed into the name or value stays exactly as typed: it's applied on Return, when the field loses
/// focus, and before saving, and an error shows under the row instead of rewriting what's being typed.
private struct EditorRow: View {
    @Bindable var editor: DocumentEditorModel
    let id: EditableDocument.NodeID
    @FocusState private var focus: Field?

    private enum Field { case key, value }

    private var node: EditableDocument.Node? { editor.document[id] }
    private var isLockedID: Bool {
        editor.document.lockIdentifier && node?.parent == nil && node?.key == "_id"
    }
    private var isArrayElement: Bool {
        node?.parent.flatMap { editor.document[$0]?.type } == .array
    }

    var body: some View {
        if let node {
            let issue = editor.document.issue(for: id)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                HStack(spacing: Spacing.s) {
                    keyField(node).frame(width: 170, alignment: .leading)
                    typeMenu(node).frame(width: 120)
                    valueEditor(node)
                    actions(node)
                }
                if let issue {
                    Label(issue.message, systemImage: "exclamationmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .help(issue?.message ?? "")
            .accessibilityElement(children: .contain)
            .accessibilityLabel(editor.document.displayKey(of: id))
            .onChange(of: focus) { old, new in
                if old == .key, new != .key { editor.commitKey(for: id) }
                if old == .value, new != .value { editor.commitText(for: id) }
            }
        }
    }

    @ViewBuilder private func keyField(_ node: EditableDocument.Node) -> some View {
        if isArrayElement || isLockedID {
            Text(editor.document.displayKey(of: id)).font(Typography.data()).foregroundStyle(.secondary)
        } else {
            TextField(String(localized: "common.field", defaultValue: "Field"), text: keyText)
                .font(Typography.data())
                .textFieldStyle(.plain)
                .foregroundStyle(node.keyError == nil ? Color.primary : .red)
                .focused($focus, equals: .key)
                .onSubmit { editor.commitKey(for: id) }
                // Escape takes back a name not applied yet; with nothing typed it goes on to the sheet (Cancel).
                .onExitCommand(perform: node.pendingKey == nil ? nil : { editor.document.revertPendingKey(for: id) })
                .disabled(editor.isLocked)
                .accessibilityLabel(String(localized: "documentEditorSheet.fieldName", defaultValue: "Field name"))
        }
    }

    /// The name as typed; nothing is renamed until it's committed.
    private var keyText: Binding<String> {
        Binding(get: { editor.document.editKey(of: id) }, set: { editor.setPendingKey($0, for: id) })
    }

    /// The value as typed; nothing is parsed (or reformatted, like "2" into "2.0") until it's committed.
    private var valueText: Binding<String> {
        Binding(
            get: { editor.document.editText(of: id, timeZone: editor.timeZone) },
            set: { editor.setPendingText($0, for: id) })
    }

    private func typeMenu(_ node: EditableDocument.Node) -> some View {
        Menu(node.type.displayName) {
            ForEach(BSONEditType.menuTypes, id: \.self) { type in
                Button(type.displayName) { editor.changeType(of: id, to: type) }
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(editor.isLocked || isLockedID || node.type == .other)
        .accessibilityLabel(
            String(localized: "documentEditorSheet.type", defaultValue: "Type: \(node.type.displayName)"))
    }

    @ViewBuilder private func valueEditor(_ node: EditableDocument.Node) -> some View {
        switch node.type {
        case .object, .array:
            Text(DisplayFormatter.preview(node.value)).font(Typography.data()).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        case .bool:
            Toggle(
                String(localized: "documentEditorSheet.value", defaultValue: "Value"),
                isOn: Binding(
                    get: { node.value == .bool(true) },
                    set: { try? editor.document.setValue(.bool($0), for: id) })
            )
            .labelsHidden()
            .disabled(editor.isLocked)
            Spacer(minLength: 0)
        case .null, .minKey, .maxKey:
            Text(node.type.displayName).font(Typography.data()).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        default:
            TextField(String(localized: "documentEditorSheet.value", defaultValue: "Value"), text: valueText)
                .font(Typography.data())
                .textFieldStyle(.plain)
                .foregroundStyle(node.textError == nil ? Color.primary : .red)
                .focused($focus, equals: .value)
                .onSubmit { editor.commitText(for: id) }
                .onExitCommand(perform: node.pendingText == nil ? nil : { editor.document.revertPendingText(for: id) })
                .disabled(editor.isLocked || isLockedID || !node.type.isTextEditable)
                .accessibilityLabel(String(localized: "documentEditorSheet.value", defaultValue: "Value"))
            if case .date(let ms) = node.value, EditableValue.isPickable(ms) {
                DatePickerButton(editor: editor, id: id, millis: ms)
                    .disabled(editor.isLocked)
            }
        }
    }

    private func actions(_ node: EditableDocument.Node) -> some View {
        Menu {
            if node.type == .object {
                Button(String(localized: "documentEditorSheet.addFieldInside", defaultValue: "Add Field Inside")) {
                    try? editor.document.addField(in: id)
                }
            }
            if node.type == .array {
                Button(String(localized: "documentEditorSheet.addElement", defaultValue: "Add Element")) {
                    try? editor.document.addElement(to: id)
                }
            }
            if isArrayElement, let parent = node.parent {
                Button(String(localized: "documentEditorSheet.addElementAfter", defaultValue: "Add Element After")) {
                    try? editor.document.addElement(to: parent, after: id)
                }
            } else if !isLockedID {
                Button(String(localized: "documentEditorSheet.addFieldAfter", defaultValue: "Add Field After")) {
                    try? editor.document.addField(in: node.parent, after: id)
                }
            }
            Divider()
            Button(String(localized: "documentEditorSheet.moveUp", defaultValue: "Move Up")) {
                _ = try? editor.document.moveUp(id)
            }
            Button(String(localized: "documentEditorSheet.moveDown", defaultValue: "Move Down")) {
                _ = try? editor.document.moveDown(id)
            }
            Divider()
            Button(String(localized: "common.delete", defaultValue: "Delete"), role: .destructive) {
                try? editor.document.delete(id)
            }
            .disabled(isLockedID)
        } label: {
            // Named by its own label: with `accessibilityLabel`, macOS 27 reads the symbol's name ("More") as well.
            Label(
                String(localized: "documentEditorSheet.fieldActions", defaultValue: "Field actions"),
                systemImage: "ellipsis.circle"
            )
            .labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(editor.isLocked)
        .help(String(localized: "documentEditorSheet.fieldActions", defaultValue: "Field actions"))
        // An identifier of its own: the symbol's name ("ellipsis.circle") stood in for one (QA F-M7-7).
        .accessibilityIdentifier(AXID.Editor.fieldActions)
    }
}

/// Opens the date picker for one date field (EDT-08); its tooltip shows the value in UTC and local time.
private struct DatePickerButton: View {
    @Bindable var editor: DocumentEditorModel
    let id: EditableDocument.NodeID
    let millis: Int64
    @State private var isShown = false
    @Environment(\.timeZone) private var localTimeZone

    var body: some View {
        let renderings = EditableValue.dateRenderings(millis, localTimeZone: localTimeZone)
        Button {
            isShown = true
        } label: {
            Image(systemName: "calendar")
        }
        .buttonStyle(.borderless)
        .help(
            String(
                localized: "documentEditorSheet.dateRenderings",
                defaultValue:
                    "UTC \(renderings.utc)\n\(String(localized: "documentEditorSheet.local", defaultValue: "Local")) \(renderings.local)"
            )
        )
        .accessibilityLabel(String(localized: "documentEditorSheet.chooseADate", defaultValue: "Choose a Date"))
        .accessibilityIdentifier(AXID.Editor.datePicker)
        .popover(isPresented: $isShown, arrowEdge: .bottom) {
            DatePickerPanel(editor: editor, id: id)
        }
    }
}

/// The date picker (EDT-08): a calendar and clock in the chosen time zone, and the value in UTC and in local time.
/// Pickers stop at minutes, so the seconds and milliseconds they don't show are kept.
struct DatePickerPanel: View {
    @Bindable var editor: DocumentEditorModel
    let id: EditableDocument.NodeID
    /// The user's time zone (the system's, unless a preview or test sets one).
    @Environment(\.timeZone) private var localTimeZone

    var body: some View {
        if case .date(let ms)? = editor.document[id]?.value {
            let renderings = EditableValue.dateRenderings(ms, localTimeZone: localTimeZone)
            VStack(alignment: .leading, spacing: Spacing.m) {
                Picker(
                    String(localized: "documentEditorSheet.timeZone", defaultValue: "Time Zone"),
                    selection: editor.usesUTCBinding
                ) {
                    Text(String(localized: "documentEditorSheet.localTime", defaultValue: "Local Time")).tag(false)
                    Text(String(localized: "documentEditorSheet.utc", defaultValue: "UTC")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                DatePicker(
                    String(localized: "documentEditorSheet.date", defaultValue: "Date"),
                    selection: Binding(
                        get: { EditableValue.date(fromMillis: ms) }, set: { editor.setDate($0, for: id) }),
                    displayedComponents: [.date, .hourAndMinute]
                )
                .datePickerStyle(.graphical)
                .labelsHidden()
                .environment(\.timeZone, editor.timeZone)
                Grid(alignment: .leading, horizontalSpacing: Spacing.s, verticalSpacing: Spacing.xxs) {
                    GridRow {
                        Text(String(localized: "documentEditorSheet.utc", defaultValue: "UTC")).foregroundStyle(
                            .secondary)
                        Text(verbatim: renderings.utc).font(Typography.data()).textSelection(.enabled)
                    }
                    GridRow {
                        Text(
                            String(
                                localized: "documentEditorSheet.localIn",
                                defaultValue: "Local (\(renderings.localTimeZone.identifier))")
                        )
                        .foregroundStyle(.secondary)
                        Text(verbatim: renderings.local).font(Typography.data()).textSelection(.enabled)
                    }
                }
                .font(.callout)
            }
            .padding(Spacing.l)
            .fixedSize()
        }
    }
}

/// Confirms a write the policy held back (EDT-05/06, CONN-08): what, where, how many; typed confirmation on
/// production. The destructive button is red and never the default.
struct ConfirmWriteSheet: View {
    let pending: PendingWrite
    let onConfirm: (String?) -> Void
    let onCancel: () -> Void
    @State private var typed = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(spacing: Spacing.s) {
                Image(
                    systemName: pending.summary.isDestructive
                        ? "exclamationmark.triangle.fill" : "questionmark.circle.fill"
                )
                .font(.largeTitle)
                .foregroundStyle(pending.summary.isDestructive ? .red : .accentColor)
                // Decorative: the title says what's asked (QA F-M7-7: it was read as "questionmark.circle.fill").
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text(pending.summary.title).font(.headline)
                    HStack(spacing: Spacing.xs) {
                        Text(verbatim: pending.summary.namespace?.description ?? pending.summary.database)
                            .font(Typography.data())
                            .foregroundStyle(.secondary)
                        if pending.summary.environment != .none {
                            EnvironmentBadge(DeploymentEnvironment(pending.summary.environment))
                        }
                    }
                }
            }
            ScrollView {
                Text(pending.summary.operationText)
                    .font(Typography.data())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 140)
            .padding(Spacing.s)
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 6))
            // What the policy warned about (every document matches, a TTL index deletes documents): the reason this
            // asks at all, so it's never left out.
            ForEach(Array(pending.summary.warnings.enumerated()), id: \.offset) { _, warning in
                Label {
                    Text(warning.message)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .font(.callout.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(AXID.Confirm.warning)
            }
            if let count = pending.summary.affectedCount {
                Text(
                    String(
                        AttributedString(
                            localized: "documentEditorSheet.documentsWillBeAffected",
                            defaultValue: "^[\(count) document](inflect: true) will be affected."
                        ).characters)
                )
                .font(.callout.weight(.medium))
            }
            if let required = pending.requiredTyping {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(
                        String(
                            localized: "documentEditorSheet.typeToConfirm",
                            defaultValue: "Type “\(required)” to confirm."))
                    TextField(required, text: $typed)
                        .font(Typography.data())
                        .accessibilityIdentifier(AXID.Confirm.typed)
                }
            }
            HStack {
                Spacer()
                Button(String(localized: "common.cancel", defaultValue: "Cancel"), action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier(AXID.Confirm.cancel)
                // The specific verb ("Delete", "Drop Collection"), translated on its own.
                Button(pending.summary.confirmVerb, role: pending.summary.isDestructive ? .destructive : nil) {
                    onConfirm(pending.requiredTyping == nil ? nil : typed)
                }
                .destructiveLabel(pending.summary.isDestructive)
                .disabled(pending.requiredTyping.map { typed != $0 } ?? false)
                .accessibilityIdentifier(AXID.Confirm.confirm)
            }
        }
        .padding(Spacing.windowMargin)
        .frame(width: 520)
        .accessibilityContainer(AXID.Confirm.sheet, label: pending.summary.title)
    }
}
