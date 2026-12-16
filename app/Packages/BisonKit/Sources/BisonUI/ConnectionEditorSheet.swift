import BisonAXID
import BisonDomain
import BisonFeatures
import SuiteCore
import SuiteDesign
import SuiteEditor
import SuiteUI
import SwiftUI
import UniformTypeIdentifiers

/// New / Edit Connection (CONN-01…05, CONN-08, CONN-16, CONN-17): the connection string on top, kept in sync with the
/// form below both ways; Test Connection results at the bottom.
struct ConnectionEditorSheet: View {
    @Bindable var editor: ConnectionEditorModel
    let workspace: WorkspaceModel
    @State private var isChoosingFile = false
    /// The sheet opens with the connection string focused, as a sheet's first field is: typing goes there, and the
    /// app's commands (⌘Q among them) reach a sheet only once something in it has focus (QA F-M7-5 re-check).
    @FocusState private var isURIFocused: Bool
    /// Which file the open panel is choosing; kept after it closes, for its completion.
    @State private var fileBeingChosen = ChosenFile.connection(.certificateAuthority)

    /// A file the connection reads: named in the connection string, or read by the SSH tunnel.
    enum ChosenFile: Hashable {
        case connection(ConnectionFile)
        case ssh(ConnectionEditorModel.SSHFile)

        /// SSH files live in `~/.ssh`, a hidden folder.
        var isSSH: Bool {
            if case .ssh = self { true } else { false }
        }
    }

    static let sectionHeight: CGFloat = 320
    /// While test results show, the section gives them room, so the sheet stays inside the main window even at its
    /// minimum size (App Review, Guideline 4: a sheet taller than its window ran off the screen).
    static let sectionHeightWithResults: CGFloat = 200
    /// The test results scroll past this height (a failure's details can be long).
    static let testResultsMaxHeight: CGFloat = 170

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.l) {
            Text(editor.title).font(.title3.weight(.semibold))
            uriField
            // Segments as wide as their labels: SwiftUI's equal segments needed 654 pt here, and on the macOS App
            // Review used they didn't squeeze, so the whole sheet ran off both its edges (Guideline 4).
            FittedSegmentedPicker(
                String(localized: "connectionEditorSheet.section", defaultValue: "Section"), selection: $editor.section,
                options: ConnectionEditorModel.Section.allCases, accessibilityIdentifier: AXID.NewConnection.section,
                label: \.title
            )
            .frame(maxWidth: .infinity)
            Group {
                switch editor.section {
                case .general: general
                case .authentication: authentication
                case .tls: tls
                case .ssh:
                    ConnectionEditorSSHSection(editor: editor) { file in
                        fileBeingChosen = .ssh(file)
                        isChoosingFile = true
                    }
                case .advanced: advanced
                case .agents: agents
                }
            }
            // A fixed height (each section's Form scrolls inside it): sized by its content, the sheet resized its
            // window in the middle of its first layout, which AppKit reports as layout recursion (QA F-M1-4), and it
            // jumped between sections.
            .frame(height: editor.testSteps.isEmpty ? Self.sectionHeight : Self.sectionHeightWithResults)
            ConnectionTestResults(editor: editor)
            footer
        }
        .padding(Spacing.windowMargin)
        .frame(width: 600)
        .defaultFocus($isURIFocused, true)
        .fileImporter(isPresented: $isChoosingFile, allowedContentTypes: [.x509Certificate, .data, .item]) { result in
            // With a bookmark: under the sandbox the path alone stops opening after relaunch.
            switch fileBeingChosen {
            case .connection(let file): Task { await workspace.chooseEditorFile(file, result) }
            case .ssh(let file): Task { await workspace.chooseEditorSSHFile(file, result) }
            }
        }
        // SSH keys and configs live in ~/.ssh, which the panel hides unless asked.
        .fileDialogDefaultDirectory(fileBeingChosen.isSSH ? ConnectionEditorModel.sshFolder : nil)
        .fileDialogBrowserOptions(fileBeingChosen.isSSH ? [.includeHiddenFiles] : [])
        // The question about a host key that this editor's Test Connection asked, and only that one: another
        // connection's question isn't the user's test, and waits for the main window (CONN-16).
        .sheet(item: hostKeyPrompt) { prompt in
            HostKeyPromptSheet(prompt: prompt) { trust in workspace.answerHostKey(prompt.id, trust: trust) }
        }
        .accessibilityContainer(AXID.NewConnection.sheet, label: editor.title)
    }

    /// Only the prompt's own buttons answer it (the sheet can't be dismissed otherwise), so the setter has nothing to
    /// do: answering here could answer the next question in line.
    private var hostKeyPrompt: Binding<HostKeyPrompt?> {
        Binding(get: { workspace.hostKeyPrompt(on: .sheet(editor.id)) }, set: { _ in })
    }

    private var uriField: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            LabeledContent(
                String(localized: "connectionEditorSheet.connectionString", defaultValue: "Connection String")
            ) {
                TextField(
                    String(localized: "connectionEditorSheet.connectionString", defaultValue: "Connection String"),
                    text: $editor.uriText
                )
                .labelsHidden()
                .font(Typography.data())
                .autocorrectionDisabled()
                .focused($isURIFocused)
                .accessibilityIdentifier(AXID.NewConnection.uri)
            }
            if let message = editor.connectionStringMessage {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(AXID.NewConnection.validation)
            }
            // Shown whichever tab is open, like the TLS warning below: the option may come from a pasted URI or
            // "Other Options".
            if let warning = editor.ignoredOptionsWarning {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                    Image(systemName: "questionmark.circle").accessibilityHidden(true)
                    Text(warning).fixedSize(horizontal: false, vertical: true)
                }
                .font(.callout)
                .foregroundStyle(.orange)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier(AXID.NewConnection.ignoredOptions)
            }
            // Shown whichever tab is open: the option may come from a pasted URI or "Other Options".
            if editor.uri.weakensTLS {
                // Icon and text aligned on the text's baseline and allowed to wrap: a `Label` here settled a point
                // taller or shorter from one layout pass to the next.
                HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                    Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
                    Text(
                        String(
                            localized: "connectionEditorSheet.tlsVerificationIsPartly",
                            defaultValue: """
                                TLS verification is partly turned off. Anyone on the network path could impersonate \
                                this server.
                                """)
                    )
                    .fixedSize(horizontal: false, vertical: true)
                }
                .font(.callout)
                .foregroundStyle(.orange)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier(AXID.NewConnection.weakTLS)
            }
        }
    }

    // MARK: Tabs

    private var general: some View {
        Form {
            TextField(
                String(localized: "common.name", defaultValue: "Name"), text: $editor.name,
                prompt: Text(editor.uri.displayHosts)
            )
            .accessibilityIdentifier(AXID.NewConnection.name)
            LabeledContent(String(localized: "connectionEditorSheet.hosts", defaultValue: "Hosts")) {
                // Monospaced value only; the label stays in the system font.
                TextField(
                    String(localized: "connectionEditorSheet.hosts", defaultValue: "Hosts"), text: hostsBinding,
                    prompt: Text(verbatim: "host:27017, host2:27017")
                )
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .font(Typography.data())
                .accessibilityIdentifier(AXID.NewConnection.hosts)
            }
            Toggle(
                String(
                    localized: "connectionEditorSheet.dnsSeedListMongodb", defaultValue: "DNS seed list (mongodb+srv)"),
                isOn: $editor.isSRV
            )
            .accessibilityIdentifier(AXID.NewConnection.srv)
            TextField(
                String(localized: "connectionEditorSheet.replicaSet", defaultValue: "Replica Set"),
                text: optional(\.replicaSet),
                prompt: Text(String(localized: "connectionEditorSheet.automatic", defaultValue: "Automatic"))
            )
            .accessibilityIdentifier(AXID.NewConnection.replicaSet)
            Picker(
                String(localized: "connectionEditorSheet.environment", defaultValue: "Environment"),
                selection: $editor.environment
            ) {
                ForEach(ConnectionEnvironment.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .accessibilityIdentifier(AXID.NewConnection.environment)
            Picker(String(localized: "connectionEditorSheet.color", defaultValue: "Color"), selection: $editor.color) {
                ForEach(ConnectionColor.allCases, id: \.self) { ConnectionColorLabel(color: $0).tag($0) }
            }
            .accessibilityIdentifier(AXID.NewConnection.color)
            TextField(
                String(localized: "connectionEditorSheet.folder", defaultValue: "Folder"), text: $editor.folder,
                prompt: Text(String(localized: "connectionEditorSheet.none", defaultValue: "None"))
            )
            .accessibilityIdentifier(AXID.NewConnection.folder)
            Toggle(
                String(
                    localized: "connectionEditorSheet.readOnlyBisonRefuses",
                    defaultValue: "Read-only (Tallhorn refuses all writes)"), isOn: $editor.isReadOnly
            )
            .accessibilityIdentifier(AXID.NewConnection.readOnly)
        }
        .formStyle(.grouped)
    }

    private var authentication: some View {
        Form {
            Picker(
                String(localized: "connectionEditorSheet.method", defaultValue: "Method"), selection: mechanismBinding
            ) {
                Text(String(localized: "connectionEditorSheet.defaultScram", defaultValue: "Default (SCRAM)")).tag(
                    AuthMechanism?.none)
                ForEach([AuthMechanism.scramSHA256, .scramSHA1], id: \.self) { Text($0.displayName).tag(Optional($0)) }
            }
            .accessibilityIdentifier(AXID.NewConnection.authMechanism)
            TextField(
                String(localized: "connectionEditorSheet.userName", defaultValue: "User Name"), text: $editor.username
            )
            .autocorrectionDisabled()
            .accessibilityIdentifier(AXID.NewConnection.username)
            SecureField(
                String(localized: "connectionEditorSheet.password", defaultValue: "Password"), text: $editor.password
            )
            .accessibilityIdentifier(AXID.NewConnection.password)
            TextField(
                String(
                    localized: "connectionEditorSheet.authenticationDatabase", defaultValue: "Authentication Database"),
                text: optional(\.authSource),
                prompt: Text(editor.uri.database ?? "admin")
            )
            .accessibilityIdentifier(AXID.NewConnection.authSource)
            Text(
                String(
                    localized: "connectionEditorSheet.thePasswordIsStored",
                    defaultValue: "The password is stored in your Keychain, never in the connection string.")
            )
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }

    private var tls: some View {
        Form {
            Toggle(String(localized: "connectionEditorSheet.useTls", defaultValue: "Use TLS"), isOn: tlsBinding)
                .accessibilityIdentifier(AXID.NewConnection.tls)
            fileRow(
                .certificateAuthority,
                title: String(localized: "connectionEditorSheet.caFile", defaultValue: "CA File"),
                placeholder: String(
                    localized: "connectionEditorSheet.systemTrustStore", defaultValue: "System trust store"),
                chooseIdentifier: AXID.NewConnection.chooseCAFile)
            fileRow(
                .clientCertificate,
                title: String(localized: "connectionEditorSheet.clientCertificate", defaultValue: "Client Certificate"),
                placeholder: String(localized: "connectionEditorSheet.none", defaultValue: "None"),
                chooseIdentifier: AXID.NewConnection.chooseClientCertificate)
            Toggle(
                String(
                    localized: "connectionEditorSheet.allowInvalidCertificates",
                    defaultValue: "Allow invalid certificates"), isOn: flag(\.tlsAllowInvalidCertificates)
            )
            .disabled(!editor.uri.usesTLS)
            .accessibilityIdentifier(AXID.NewConnection.allowInvalidCertificates)
            Toggle(
                String(
                    localized: "connectionEditorSheet.allowInvalidHostNames", defaultValue: "Allow invalid host names"),
                isOn: flag(\.tlsAllowInvalidHostnames)
            )
            .disabled(!editor.uri.usesTLS)
            .accessibilityIdentifier(AXID.NewConnection.allowInvalidHostNames)

        }
        .formStyle(.grouped)
    }

    /// A file the connection uses (CA file, client certificate): its path, Clear, and Choose… (which also keeps a
    /// bookmark, so the file still opens after relaunch).
    private func fileRow(_ file: ConnectionFile, title: String, placeholder: String, chooseIdentifier: String)
        -> some View
    {
        let path = editor.uri.path(of: file)
        return LabeledContent(title) {
            // Trailing, next to its buttons, like the form's other values.
            HStack {
                Spacer(minLength: Spacing.s)
                Text(path ?? placeholder)
                    .foregroundStyle(path == nil ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path ?? "")
                if path != nil {
                    Button(String(localized: "connectionEditorSheet.clear", defaultValue: "Clear")) {
                        editor.setFile(file, path: nil, bookmark: nil)
                    }
                }
                Button(String(localized: "connectionEditorSheet.choose", defaultValue: "Choose…")) {
                    fileBeingChosen = .connection(file)
                    isChoosingFile = true
                }
                .accessibilityIdentifier(chooseIdentifier)
            }
        }
        .disabled(!editor.uri.usesTLS)
    }

    private var agents: some View {
        Form {
            Picker(
                String(localized: "connectionEditorSheet.aiAgentsCan", defaultValue: "AI agents can"),
                selection: Binding(get: { editor.effectiveAgentLevel }, set: { editor.agentLevel = $0 })
            ) {
                ForEach(editor.availableAgentLevels, id: \.self) { level in
                    Text(level.displayName).tag(level)
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier(AXID.NewConnection.agentLevel)
            Text(editor.effectiveAgentLevel.explanation)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if editor.environment == .production {
                Label(
                    String(
                        localized: "connectionEditorSheet.productionConnectionsAreLimited",
                        defaultValue: "Production connections are limited to Read for agents."),
                    systemImage: "lock.fill"
                )
                .foregroundStyle(.secondary)
            }
            if editor.effectiveAgentLevel != .blocked {
                Picker(
                    String(localized: "connectionEditorSheet.agentDatabases", defaultValue: "Databases"),
                    selection: $editor.limitsAgentDatabases
                ) {
                    Text(String(localized: "connectionEditorSheet.allDatabases", defaultValue: "All Databases"))
                        .tag(false)
                    Text(String(localized: "connectionEditorSheet.onlyTheseDatabases", defaultValue: "Only These"))
                        .tag(true)
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier(AXID.NewConnection.agentDatabaseScope)
                if editor.limitsAgentDatabases {
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        Text(String(localized: "connectionEditorSheet.databaseNames", defaultValue: "Database names"))
                        databaseNamesEditor
                        if let problem = editor.agentDatabasesProblem {
                            Label(problem, systemImage: "exclamationmark.triangle")
                                .font(.callout)
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier(AXID.NewConnection.agentDatabasesProblem)
                        }
                    }
                    Text(
                        String(
                            localized: "connectionEditorSheet.agentDatabasesHelp",
                            defaultValue:
                                "One per line. Agents can't see or use any other database on this connection, including through $lookup or $unionWith."
                        )
                    )
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
    }

    /// One name per line. A text view, not a vertical text field: Return there would save the sheet instead of
    /// starting the next line.
    private var databaseNamesEditor: some View {
        PlainTextEditor(
            text: $editor.agentDatabasesText,
            accessibilityLabel: String(
                localized: "connectionEditorSheet.databaseNames", defaultValue: "Database names"),
            accessibilityIdentifier: AXID.NewConnection.agentDatabases
        )
        .padding(Spacing.xs)
        .frame(height: 76)
        .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: Radius.field))
        .overlay(RoundedRectangle(cornerRadius: Radius.field).stroke(Color(nsColor: .separatorColor)))
        .overlay(alignment: .topLeading) {
            if editor.agentDatabasesText.isEmpty {
                // Where the text view draws its first line (its inset plus the line's own padding).
                Text(verbatim: "sales\nanalytics")
                    .font(Typography.data())
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, Spacing.s)
                    .padding(.horizontal, Spacing.m)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private var advanced: some View {
        Form {
            Picker(
                String(localized: "connectionEditorSheet.readPreference", defaultValue: "Read Preference"),
                selection: readPreferenceBinding
            ) {
                Text(String(localized: "connectionEditorSheet.defaultPrimary", defaultValue: "Default (Primary)")).tag(
                    ReadPreference?.none)
                ForEach(ReadPreference.allCases, id: \.self) { Text($0.displayName).tag(Optional($0)) }
            }
            .accessibilityIdentifier(AXID.NewConnection.readPreference)
            Toggle(
                String(localized: "connectionEditorSheet.directConnection", defaultValue: "Direct connection"),
                isOn: directBinding
            )
            .accessibilityIdentifier(AXID.NewConnection.directConnection)
            TextField(
                String(localized: "connectionEditorSheet.appName", defaultValue: "App Name"), text: optional(\.appName),
                prompt: Text(verbatim: "Tallhorn")
            )
            .accessibilityIdentifier(AXID.NewConnection.appName)
            TextField(
                String(localized: "connectionEditorSheet.connectTimeoutMs", defaultValue: "Connect Timeout (ms)"),
                text: number(\.connectTimeoutMS), prompt: Text("10000")
            )
            .accessibilityIdentifier(AXID.NewConnection.connectTimeout)
            TextField(
                String(
                    localized: "connectionEditorSheet.serverSelectionTimeoutMs",
                    defaultValue: "Server Selection Timeout (ms)"), text: number(\.serverSelectionTimeoutMS),
                prompt: Text("10000")
            )
            .accessibilityIdentifier(AXID.NewConnection.serverSelectionTimeout)
            TextField(
                String(localized: "connectionEditorSheet.socketTimeoutMs", defaultValue: "Socket Timeout (ms)"),
                text: number(\.socketTimeoutMS), prompt: Text("300000")
            )
            .accessibilityIdentifier(AXID.NewConnection.socketTimeout)
            LabeledContent(String(localized: "connectionEditorSheet.otherOptions", defaultValue: "Other Options")) {
                TextField(
                    String(localized: "connectionEditorSheet.otherOptions", defaultValue: "Other Options"),
                    text: $editor.extraOptionsText,
                    prompt: Text(verbatim: "retryWrites=true"), axis: .vertical
                )
                .labelsHidden()
                .lineLimit(2...5)
                .font(Typography.data())
                .accessibilityIdentifier(AXID.NewConnection.otherOptions)
            }
        }
        .formStyle(.grouped)
    }

    private var footer: some View {
        HStack {
            Button(String(localized: "connectionEditorSheet.testConnection", defaultValue: "Test Connection")) {
                Task { await workspace.testEditorConnection() }
            }
            .disabled(!editor.canTest || editor.isTesting)
            .accessibilityIdentifier(AXID.NewConnection.test)
            Spacer()
            Button(String(localized: "common.cancel", defaultValue: "Cancel")) { workspace.cancelEditor() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier(AXID.NewConnection.cancel)
            Button(
                editor.mode == .new
                    ? String(localized: "connectionEditorSheet.addConnection", defaultValue: "Add Connection")
                    : String(localized: "common.save", defaultValue: "Save")
            ) {
                Task { await workspace.commitEditor() }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!editor.canSave)
            .help(editor.saveProblem ?? "")
            .accessibilityIdentifier(AXID.NewConnection.add)
        }
    }

    // MARK: Bindings into the parsed URI

    private var hostsBinding: Binding<String> {
        Binding(get: { editor.hostsText }, set: { editor.hostsText = $0 })
    }

    private func optional(_ keyPath: WritableKeyPath<MongoURI, String?>) -> Binding<String> {
        Binding(
            get: { editor.uri[keyPath: keyPath] ?? "" },
            set: { value in editor.edit { $0[keyPath: keyPath] = value.isEmpty ? nil : value } })
    }

    private func number(_ keyPath: WritableKeyPath<MongoURI, Int?>) -> Binding<String> {
        Binding(
            get: { editor.uri[keyPath: keyPath].map(String.init) ?? "" },
            set: { value in editor.edit { $0[keyPath: keyPath] = Int(value.filter(\.isNumber)) } })
    }

    private func flag(_ keyPath: WritableKeyPath<MongoURI, Bool>) -> Binding<Bool> {
        Binding(get: { editor.uri[keyPath: keyPath] }, set: { value in editor.edit { $0[keyPath: keyPath] = value } })
    }

    private var tlsBinding: Binding<Bool> {
        Binding(get: { editor.uri.usesTLS }, set: { value in editor.edit { $0.tls = value } })
    }

    private var directBinding: Binding<Bool> {
        Binding(
            get: { editor.uri.directConnection ?? false },
            set: { value in editor.edit { $0.directConnection = value ? true : nil } })
    }

    private var mechanismBinding: Binding<AuthMechanism?> {
        Binding(get: { editor.uri.authMechanism }, set: { value in editor.edit { $0.authMechanism = value } })
    }

    private var readPreferenceBinding: Binding<ReadPreference?> {
        Binding(get: { editor.uri.readPreference }, set: { value in editor.edit { $0.readPreference = value } })
    }
}

/// The Test Connection step list (CONN-05).
struct ConnectionTestResults: View {
    let editor: ConnectionEditorModel

    var body: some View {
        if !editor.testSteps.isEmpty {
            // It hugs the usual four steps and scrolls the long ones (SSH steps, a failure's details).
            CappedHeight(maximum: ConnectionEditorSheet.testResultsMaxHeight) {
                ScrollView { steps.padding(Spacing.s) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(AXID.NewConnection.testResults)
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if editor.testResultsAreOutdated {
                // The settings changed since: these results are about the old ones (QA F-M3-3).
                Label(
                    String(
                        localized: "connectionEditorSheet.testResultsOutdated",
                        defaultValue:
                            "These results are for the settings before your changes. Test again to check these."),
                    systemImage: "clock.arrow.circlepath"
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier(AXID.NewConnection.testOutdated)
            }
            ForEach(editor.testSteps) { step in
                ConnectionTestRow(step: step)
                    .opacity(editor.testResultsAreOutdated ? 0.45 : 1)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(AXID.NewConnection.testStep(step.kind.rawValue))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ConnectionTestRow: View {
    let step: ConnectionTestStep

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            icon.frame(width: 16)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                HStack {
                    Text(step.kind.title).font(.callout.weight(.medium))
                    Spacer()
                    if let duration = step.duration {
                        Text(DocumentsView.format(duration)).font(.caption).monospacedDigit().foregroundStyle(
                            .secondary)
                    }
                }
                detail
            }
        }
    }

    @ViewBuilder private var icon: some View {
        switch step.status {
        case .running: ProgressView().controlSize(.mini)
        case .passed: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        case .skipped: Image(systemName: "minus.circle").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var detail: some View {
        switch step.status {
        case .running: EmptyView()
        case .passed(let text), .skipped(let text):
            Text(text).font(.callout).foregroundStyle(.secondary)
        case .failed(let problem):
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(problem.title).font(.callout)
                if let suggestion = problem.recoverySuggestion {
                    Text(suggestion).font(.callout).foregroundStyle(.secondary)
                }
                if let details = problem.details {
                    DisclosureGroup(String(localized: "connectionEditorSheet.details", defaultValue: "Details")) {
                        Text(details).font(Typography.data()).textSelection(.enabled)
                    }
                    .font(.caption)
                }
            }
        }
    }
}

extension ConnectionEditorModel.Section {
    var title: String {
        switch self {
        case .general: String(localized: "connectionEditorSheet.general", defaultValue: "General")
        case .authentication: String(localized: "connectionEditorSheet.authentication", defaultValue: "Authentication")
        case .tls: String(localized: "connectionEditorSheet.tls", defaultValue: "TLS")
        case .ssh: String(localized: "connectionEditorSheet.ssh", defaultValue: "SSH")
        case .advanced: String(localized: "connectionEditorSheet.advanced", defaultValue: "Advanced")
        case .agents: String(localized: "common.agents", defaultValue: "Agents")
        }
    }
}

extension ConnectionEnvironment {
    var title: String {
        switch self {
        case .none: String(localized: "connectionEditorSheet.none", defaultValue: "None")
        case .development: String(localized: "connectionEditorSheet.development", defaultValue: "Development")
        case .staging: String(localized: "connectionEditorSheet.staging", defaultValue: "Staging")
        case .production: String(localized: "connectionEditorSheet.production", defaultValue: "Production")
        }
    }
}

/// A connection color as a menu item: its name and a swatch in that color. A tinted SF Symbol would turn black in a
/// pop-up's menu (menus draw template images in their text color); the swatch image keeps its color.
struct ConnectionColorLabel: View {
    let color: ConnectionColor

    var body: some View {
        Label {
            Text(color.title)
        } icon: {
            if let swatch = color.nsSwatch {
                ColorSwatch.image(swatch)
            } else {
                Image(systemName: "circle.dashed")
            }
        }
    }
}

extension ConnectionColor {
    var title: String {
        switch self {
        case .none: String(localized: "connectionEditorSheet.none", defaultValue: "None")
        case .red: String(localized: "connectionEditorSheet.red", defaultValue: "Red")
        case .orange: String(localized: "connectionEditorSheet.orange", defaultValue: "Orange")
        case .yellow: String(localized: "connectionEditorSheet.yellow", defaultValue: "Yellow")
        case .green: String(localized: "connectionEditorSheet.green", defaultValue: "Green")
        case .blue: String(localized: "connectionEditorSheet.blue", defaultValue: "Blue")
        case .purple: String(localized: "connectionEditorSheet.purple", defaultValue: "Purple")
        case .gray: String(localized: "connectionEditorSheet.gray", defaultValue: "Gray")
        }
    }

    var swatch: Color { nsSwatch.map { Color(nsColor: $0) } ?? .secondary }

    /// The color itself; `nil` for no color.
    var nsSwatch: NSColor? {
        switch self {
        case .none: nil
        case .red: .systemRed
        case .orange: .systemOrange
        case .yellow: .systemYellow
        case .green: .systemGreen
        case .blue: .systemBlue
        case .purple: .systemPurple
        case .gray: .systemGray
        }
    }
}

extension AgentLevel {
    var explanation: String {
        switch self {
        case .blocked:
            String(
                localized: "connectionEditorSheet.agentsCantSeeThis", defaultValue: "Agents can't see this connection.")
        case .showInApp:
            String(
                localized: "connectionEditorSheet.agentsCanOpenThis",
                defaultValue:
                    "Agents can open this connection and show queries in Tallhorn, but never see the documents.")
        case .read:
            String(
                localized: "connectionEditorSheet.agentsCanQueryDocuments",
                defaultValue: "Agents can query documents. Redacted fields stay hidden.")
        case .readWrite:
            String(
                localized: "connectionEditorSheet.agentsCanAlsoInsert",
                defaultValue: "Agents can also insert, update and delete documents, with your approval as configured.")
        }
    }
}
