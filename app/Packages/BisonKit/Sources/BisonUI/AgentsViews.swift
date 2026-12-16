import BisonAXID
import BisonDomain
import BisonFeatures
import MCPAudit
import MCPPolicy
import SuiteCore
import SuiteDesign
import SuiteEditor
import SuiteUI
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Settings ▸ Agents (MCP-01, MCP-13, MCP-20, MCP-03)

struct AgentsSettingsPane: View {
    @Bindable var agents: AgentsHost
    @Environment(\.openWindow) private var openWindow
    @State private var showsToken = false
    @State private var confirmsRegenerate = false
    @State private var clientSetup: ClientSetupModel?
    /// Edited as free text and parsed on commit, so a new line can be started while typing.
    @State private var patternsText = ""
    /// An edit of the redaction patterns that drops default ones, waiting for the user to confirm it.
    @State private var pendingPatterns: PendingPatterns?

    var body: some View {
        Form {
            Section {
                Toggle(
                    String(localized: "agents.allowAiAgentsTo", defaultValue: "Allow AI agents to use Tallhorn"),
                    isOn: Self.enabledBinding(agents)
                )
                .accessibilityIdentifier(AXID.Agents.enable)
                status
                if let warning = Self.incompleteLogWarning(dropped: agents.droppedAuditRecords) {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                if !agents.preferences.isEnabled {
                    // Off means nothing listens, so configured clients get a connection error rather than a message.
                    Text(
                        String(
                            localized: "agents.offMeansNotListening",
                            defaultValue:
                                "While this is off, Tallhorn doesn't listen for agents, so configured clients report that they can't connect."
                        )
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
            } footer: {
                Text(
                    String(
                        localized:
                            "agents.agentsConnectOverA",
                        defaultValue:
                            "Agents connect over a local HTTP address that only this Mac can reach. Each connection decides what agents may do (Connection ▸ Edit ▸ Agents); new connections are Blocked."
                    )
                )
                .foregroundStyle(.secondary)
            }
            Section(String(localized: "agents.accessToken", defaultValue: "Access Token")) {
                LabeledContent(String(localized: "agents.token", defaultValue: "Token")) {
                    HStack {
                        Text(showsToken ? agents.token : String(repeating: "•", count: 16))
                            .font(Typography.data())
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button(
                            showsToken
                                ? String(localized: "agents.hide", defaultValue: "Hide")
                                : String(localized: "agents.show", defaultValue: "Show")
                        ) {
                            showsToken.toggle()
                        }
                        Button(String(localized: "common.copy", defaultValue: "Copy")) { copy(agents.token) }.disabled(
                            agents.token.isEmpty)
                        Button(String(localized: "agents.regenerateEllipsis", defaultValue: "Regenerate…")) {
                            confirmsRegenerate = true
                        }
                    }
                }
                TextField(
                    String(localized: "agents.port", defaultValue: "Port"),
                    // 0 (pick a free port) shows as empty, so the "Automatic" prompt appears.
                    value: Binding<Int?>(
                        get: { agents.preferences.port == 0 ? nil : Int(agents.preferences.port) },
                        set: { agents.preferences.port = UInt16(clamping: $0 ?? 0) }),
                    format: .number.grouping(.never),
                    prompt: Text(String(localized: "agents.automatic", defaultValue: "Automatic"))
                )
                .help(
                    String(
                        localized: "agents.leaveEmptyToKeep",
                        defaultValue: "Leave empty to let Tallhorn pick a free port and keep it from then on"))
                if let move = agents.portMove {
                    VStack(alignment: .leading) {
                        Label(
                            String(localized: "agents.addressChanged", defaultValue: "The agent address changed"),
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .foregroundStyle(.orange)
                        Text(Self.portMoveDetail(move)).foregroundStyle(.secondary)
                        Button(String(localized: "common.dismiss", defaultValue: "Dismiss")) {
                            agents.dismissPortMove()
                        }
                        .accessibilityIdentifier(AXID.Agents.dismissPortMove)
                    }
                    .accessibilityContainer(
                        AXID.Agents.portMoved,
                        label: String(localized: "agents.addressChanged", defaultValue: "The agent address changed"))
                }
                if let problem = agents.tokenProblem {
                    Label(problem.title, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
            Section(String(localized: "agents.safety", defaultValue: "Safety")) {
                Picker(
                    String(localized: "agents.confirmAgentWrites", defaultValue: "Confirm agent writes"),
                    selection: $agents.preferences.confirmation
                ) {
                    Text(String(localized: "agents.always", defaultValue: "Always")).tag(
                        AgentConfirmationSetting.always)
                    Text(String(localized: "agents.onlyOnProduction", defaultValue: "Only on production")).tag(
                        AgentConfirmationSetting.onlyProduction)
                    Text(
                        String(localized: "agents.neverNonProductionOnly", defaultValue: "Never (non-production only)")
                    ).tag(AgentConfirmationSetting.never)
                }
                Stepper(
                    String(
                        localized: "agents.documentsPerCall",
                        defaultValue: "Documents per call: \(agents.preferences.maxDocumentsPerCall)"),
                    value: $agents.preferences.maxDocumentsPerCall, in: 10...500, step: 10)
                Toggle(
                    String(
                        localized: "agents.bringBisonToFront",
                        defaultValue: "Bring Tallhorn to front when an agent opens something"),
                    isOn: $agents.preferences.bringToFront)
                Toggle(
                    String(
                        localized: "agents.shareSelectedDocumentsWith",
                        defaultValue: "Share selected documents with agents"),
                    isOn: $agents.preferences.shareSelectedDocuments)
                LabeledContent(String(localized: "agents.redactedFields", defaultValue: "Redacted fields")) {
                    // A plain text editor, so Return starts a new line (a vertical TextField submitted on Return and
                    // left the list selected, so the next keystroke replaced every pattern: QA F-M13-1). The list is
                    // applied when editing ends.
                    PlainTextEditor(
                        text: $patternsText,
                        accessibilityLabel: String(localized: "agents.redactedFields", defaultValue: "Redacted fields"),
                        accessibilityIdentifier: AXID.Agents.redactionPatterns, onEndEditing: commitPatterns
                    )
                    .padding(Spacing.xs)
                    .frame(height: 120)
                    .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: Radius.field))
                    .overlay(RoundedRectangle(cornerRadius: Radius.field).stroke(Color(nsColor: .separatorColor)))
                    .help(
                        String(
                            localized: "agents.fieldNamePatternsWith",
                            defaultValue:
                                "Field-name patterns (with * wildcards), one per line, whose values agents never see")
                    )
                }
                let removed = agents.preferences.removedDefaultPatterns
                if !removed.isEmpty {
                    // Removing a default is allowed, but never silent: agents would start seeing those values.
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        Text(
                            String(
                                localized: "agents.defaultPatternsRemoved",
                                defaultValue:
                                    "Agents can now see fields matching \(removed.joined(separator: ", ")).")
                        )
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button(String(localized: "agents.restoreDefaults", defaultValue: "Restore Defaults")) {
                            agents.preferences.restoreDefaultPatterns()
                            patternsText = agents.preferences.patternsText
                        }
                        .help(
                            String(
                                localized: "agents.restoreDefaultsHelp",
                                defaultValue: "Add the removed default patterns back, keeping your own")
                        )
                        .accessibilityIdentifier(AXID.Agents.restoreDefaultPatterns)
                    }
                }
            }
            Section {
                Button(String(localized: "agents.connectAClient", defaultValue: "Connect a Client…")) {
                    clientSetup = ClientSetupModel(serverURL: agents.serverURL, token: agents.token)
                }
                .accessibilityIdentifier(AXID.Agents.connectClient)
                Button(String(localized: "agents.showAgentActivity", defaultValue: "Show Agent Activity")) {
                    openWindow(id: SceneID.audit)
                }
                .accessibilityIdentifier(AXID.Agents.showActivity)
            }
        }
        .formStyle(.grouped)
        .onAppear { patternsText = agents.preferences.patternsText }
        // Closing Settings can't ask, so an edit that drops default patterns keeps them.
        .onDisappear { applyPatterns(keepingDefaults: true) }
        .confirmationDialog(
            String(localized: "agents.letAgentsSeeTheseFields", defaultValue: "Let agents see these fields?"),
            isPresented: Binding(get: { pendingPatterns != nil }, set: { if !$0 { pendingPatterns = nil } }),
            titleVisibility: .visible, presenting: pendingPatterns
        ) { pending in
            Button(String(localized: "agents.stopRedacting", defaultValue: "Stop Redacting"), role: .destructive) {
                agents.preferences.redactionPatterns = pending.patterns
                pendingPatterns = nil
            }
            Button(String(localized: "agents.keepRedacting", defaultValue: "Keep Redacting"), role: .cancel) {
                agents.preferences.redactionPatterns = pending.patterns + pending.dropped
                patternsText = agents.preferences.patternsText
                pendingPatterns = nil
            }
        } message: { pending in
            Text(
                String(
                    localized: "agents.agentsWillSeeValues",
                    defaultValue:
                        "Agents will see the values of fields matching \(pending.dropped.joined(separator: ", ")). Tallhorn hides them by default."
                ))
        }
        .sheet(item: $clientSetup) { model in ClientSetupSheet(model: model) }
        .sheet(isPresented: Self.consentBinding(agents)) {
            AgentsConsentSheet(allow: { Task { await agents.confirmEnable() } }, cancel: agents.cancelEnable)
        }
        .confirmationDialog(
            String(localized: "agents.regenerateTheAccessToken", defaultValue: "Regenerate the access token?"),
            isPresented: $confirmsRegenerate,
            titleVisibility: .visible
        ) {
            Button(String(localized: "agents.regenerateConfirm", defaultValue: "Regenerate"), role: .destructive) {
                agents.regenerateToken()
            }
        } message: {
            Text(
                String(
                    localized: "agents.agentsConfiguredWithThe",
                    defaultValue: "Agents configured with the old token stop working until you update them."))
        }
        .accessibilityContainer(AXID.Agents.settings, label: String(localized: "common.agents", defaultValue: "Agents"))
    }

    @ViewBuilder private var status: some View {
        switch agents.status {
        case .off:
            Label(String(localized: "agents.off", defaultValue: "Off"), systemImage: "circle").foregroundStyle(
                .secondary)
        case .running:
            LabeledContent(String(localized: "agents.address", defaultValue: "Address")) {
                HStack {
                    Text(agents.serverURL?.absoluteString ?? "").font(Typography.data()).textSelection(.enabled)
                    Button(String(localized: "common.copy", defaultValue: "Copy")) {
                        copy(agents.serverURL?.absoluteString ?? "")
                    }
                }
            }
            .accessibilityIdentifier(AXID.Agents.address)
        case .failed(let problem):
            VStack(alignment: .leading) {
                Label(problem.title, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                if let suggestion = problem.recoverySuggestion { Text(suggestion).foregroundStyle(.secondary) }
            }
        }
    }

    private func copy(_ text: String) { SecretPasteboard.copy(text) }

    /// Why the address and token changed and what to do. Port numbers without grouping ("53725", not "53,725").
    static func portMoveDetail(_ move: AgentPreferences.PortMove) -> String {
        let from = String(move.from)
        let to = String(move.to)
        return String(
            localized: "agents.portMovedDetail",
            defaultValue:
                "Another app was using port \(from), so agents now use port \(to) with a new token. Your AI apps may have sent their requests to that app. Set them up again (Connect a Client)."
        )
    }

    /// The switch shows whether agents are on; turning it on goes through the consent sheet (MCP-01).
    static func enabledBinding(_ agents: AgentsHost) -> Binding<Bool> {
        Binding(get: { agents.preferences.isEnabled }, set: { agents.setEnabled($0) })
    }

    /// The consent sheet shows while the host asks; dismissing it (Escape) declines.
    static func consentBinding(_ agents: AgentsHost) -> Binding<Bool> {
        Binding(get: { agents.isAskingToEnable }, set: { if !$0 { agents.cancelEnable() } })
    }

    /// Every request is meant to be recorded (MCP-40): a log missing some says so. Nil while none were lost.
    static func incompleteLogWarning(dropped: Int) -> String? {
        guard dropped > 0 else { return nil }
        return String(
            AttributedString(
                localized: "agents.auditIncomplete",
                defaultValue:
                    "^[\(dropped) agent request](inflect: true) couldn't be saved to Agent Activity, so the log is incomplete."
            ).characters)
    }

    /// The edited list, when it drops none of the default patterns in effect; otherwise the user confirms first.
    private func commitPatterns() {
        let patterns = AgentPreferences.parsePatterns(patternsText)
        guard patterns != agents.preferences.redactionPatterns else { return }
        let dropped = agents.preferences.defaultPatternsDropped(by: patterns)
        if dropped.isEmpty {
            agents.preferences.redactionPatterns = patterns
        } else {
            pendingPatterns = PendingPatterns(patterns: patterns, dropped: dropped)
        }
    }

    private func applyPatterns(keepingDefaults: Bool) {
        let patterns = AgentPreferences.parsePatterns(patternsText)
        let dropped = keepingDefaults ? agents.preferences.defaultPatternsDropped(by: patterns) : []
        if patterns + dropped != agents.preferences.redactionPatterns {
            agents.preferences.redactionPatterns = patterns + dropped
        }
    }

    /// Patterns the user typed and the default ones they'd drop.
    struct PendingPatterns {
        var patterns: [String]
        var dropped: [String]
    }
}

// MARK: - Paused client banner (MCP-24)

/// Shown across the top of the main window when Bison paused a client after repeated denied requests.
struct PausedClientBanner: View {
    let paused: AgentsHost.PausedClient
    let resume: () -> Void
    let dismiss: () -> Void
    /// The time is shown in the Mac's zone; snapshots fix it so they don't depend on where they run.
    var timeZone: TimeZone = .autoupdatingCurrent
    var locale: Locale = .autoupdatingCurrent

    var body: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: "hand.raised.fill").foregroundStyle(.orange).accessibilityHidden(true)
            Text(
                String(
                    localized: "agents.clientPaused",
                    defaultValue:
                        "Tallhorn paused “\(paused.clientName)” until \(untilText) after repeated refused requests."
                )
            )
            .lineLimit(2)
            .help(
                String(
                    localized: "agents.pauseCoversToken",
                    defaultValue: "The pause applies to every client that uses Tallhorn's access token."))
            Spacer(minLength: Spacing.s)
            Button(String(localized: "agents.letItContinue", defaultValue: "Let It Continue"), action: resume)
                .help(
                    String(
                        localized: "agents.letItContinueHelp",
                        defaultValue:
                            "End the pause now for every client using the access token; requests are checked as usual"
                    )
                )
                .accessibilityIdentifier(AXID.Agents.resumePaused)
            Button(String(localized: "common.dismiss", defaultValue: "Dismiss"), systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(String(localized: "agents.hideThisNotice", defaultValue: "Hide this notice; the pause continues"))
        }
        .controlSize(.small)
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, Spacing.s)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityContainer(
            AXID.Agents.pausedBanner, label: String(localized: "agents.clientPausedLabel", defaultValue: "Agent paused")
        )
    }

    private var untilText: String {
        paused.until.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone))
    }
}

/// Sizes in the Agents views that the spacing scale doesn't cover.
enum AgentsLayout {
    /// The robot glyph, and the button's hit target around it.
    static let glyphSize: CGFloat = 16
    static let buttonTarget: CGFloat = 24
    static let feedWidth: CGFloat = 380
    static let feedEmptyHeight: CGFloat = 60
    static let clientFieldWidth: CGFloat = 160
    static let detailHeight: CGFloat = 120
}

// MARK: - Toolbar popover (UI-07, MCP-42)

/// The agent status button at the trailing end of the status bars (MCP-42): a robot tinted by what agents may do,
/// opening the recent-activity feed.
struct AgentsStatusButton: View {
    let agents: AgentsHost
    @State private var showsFeed = false

    var body: some View {
        Button {
            showsFeed.toggle()
        } label: {
            RobotGlyph()
                .foregroundStyle(agents.indicator.tint)
                .frame(width: AgentsLayout.glyphSize, height: AgentsLayout.glyphSize)
                .frame(minWidth: AgentsLayout.buttonTarget, minHeight: AgentsLayout.buttonTarget)
                .overlay(alignment: .topTrailing) {
                    if !agents.pendingApprovals.isEmpty {
                        // Requests wait for the user: the one in the approval panel and those queued (UI-07).
                        Text(agents.pendingApprovals.count.formatted())
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, Spacing.xs)
                            .background(Capsule().fill(.red))
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.borderless)
        .help(summary)
        .accessibilityLabel(String(localized: "agents.agentActivity", defaultValue: "Agent Activity"))
        .accessibilityValue(summary)
        .accessibilityIdentifier(AXID.Agents.toolbar)
        .popover(isPresented: $showsFeed, arrowEdge: .top) { AgentsFeed(agents: agents) }
    }

    private var summary: String {
        let waiting = agents.pendingApprovals.count
        guard waiting > 0 else { return agents.indicator.summary }
        return agents.indicator.summary + " · "
            + String(
                AttributedString(
                    localized: "agents.pendingCount",
                    defaultValue: "^[\(waiting) request](inflect: true) waiting for approval"
                ).characters)
    }
}

extension AgentIndicator {
    /// Gray when off, green when agents can only read, orange when they can write.
    var tint: Color {
        switch self {
        case .off: .secondary
        case .readOnly: .green
        case .readWrite: .orange
        }
    }

    /// The tooltip and VoiceOver value: the tint is never the only signal.
    var summary: String {
        switch self {
        case .off: String(localized: "agents.agentAccessIsOff", defaultValue: "Agent access is off")
        case .readOnly: String(localized: "agents.agentAccessIsOn", defaultValue: "Agent access is on · read only")
        case .readWrite:
            String(
                localized: "agents.agentAccessIsOnSome",
                defaultValue: "Agent access is on · some connections allow writes")
        }
    }
}

/// A small robot drawn in the current foreground style. SF Symbols has no robot, and this reads as "agent" at a
/// glance where `sparkles` didn't.
struct RobotGlyph: View {
    var body: some View {
        Canvas { context, size in
            let unit = min(size.width, size.height) / 16
            func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
                CGRect(x: x * unit, y: y * unit, width: w * unit, height: h * unit)
            }
            let shading = GraphicsContext.Shading.foreground
            // Antenna.
            context.fill(Path(ellipseIn: rect(6.75, 0.5, 2.5, 2.5)), with: shading)
            context.fill(Path(rect(7.4, 2.5, 1.2, 2.5)), with: shading)
            // Head.
            let head = Path(roundedRect: rect(2, 5, 12, 9.5), cornerRadius: 2.75 * unit)
            context.stroke(head, with: shading, lineWidth: 1.5 * unit)
            // Ears.
            context.fill(Path(roundedRect: rect(0, 8, 1.6, 3.5), cornerRadius: 0.6 * unit), with: shading)
            context.fill(Path(roundedRect: rect(14.4, 8, 1.6, 3.5), cornerRadius: 0.6 * unit), with: shading)
            // Eyes.
            context.fill(Path(ellipseIn: rect(4.75, 8, 2.3, 2.3)), with: shading)
            context.fill(Path(ellipseIn: rect(8.95, 8, 2.3, 2.3)), with: shading)
        }
        .accessibilityHidden(true)
    }
}

struct AgentsFeed: View {
    let agents: AgentsHost
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack {
                Text(String(localized: "agents.agentActivity", defaultValue: "Agent Activity")).font(.headline)
                Spacer()
                Button(String(localized: "agents.showAll", defaultValue: "Show All")) { openWindow(id: SceneID.audit) }
                    .buttonStyle(.link)
                    .help(
                        String(
                            localized: "agents.showAllHelp", defaultValue: "Open Agent Activity with every request"))
            }
            if !agents.pendingApprovals.isEmpty {
                PendingApprovalRows(approvals: agents.pendingApprovals)
                Divider()
            }
            if agents.recentCalls.isEmpty {
                Text(
                    agents.preferences.isEnabled
                        ? String(localized: "agents.noAgentRequestsYet", defaultValue: "No agent requests yet.")
                        : String(
                            localized: "agents.agentAccessIsOffTurn",
                            defaultValue: "Agent access is off. Turn it on in Settings ▸ Agents.")
                )
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: AgentsLayout.feedEmptyHeight)
            } else {
                ForEach(agents.recentCalls.prefix(20), id: \.self) { record in AuditRow(record: record) }
            }
        }
        .padding(Spacing.m)
        .frame(width: AgentsLayout.feedWidth)
        .accessibilityContainer(
            AXID.Agents.feed, label: String(localized: "agents.agentActivity", defaultValue: "Agent Activity"))
    }
}

/// The feed's "Waiting for Approval" section (MCP-42).
struct PendingApprovalRows: View {
    let approvals: [PendingApproval]

    var body: some View {
        Text(String(localized: "agents.waitingForApproval", defaultValue: "Waiting for Approval"))
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
        ForEach(approvals) { approval in
            HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                Image(systemName: "hourglass").foregroundStyle(.orange).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text(approval.title).lineLimit(2).help(approval.title)
                    Text(approval.clientName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Text(approval.startedAt, format: .dateTime.hour().minute().second())
                    .font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

struct AuditRow: View {
    let record: AuditRecord

    var body: some View {
        // Tools, client names and namespaces are what agents sent: drawn through `DisplayText`, never raw.
        let detail = [record.displayClientName, record.displayNamespace].compactMap { $0 }.joined(separator: " · ")
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            Image(systemName: AuditRow.symbol(record.decision)).foregroundStyle(AuditRow.color(record.decision))
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(record.displayTool).font(Typography.data().weight(.medium)).lineLimit(1).truncationMode(.tail)
                    .help(record.displayTool)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .help(detail)
            }
            Spacer()
            Text(record.timestamp, format: .dateTime.hour().minute().second()).font(.caption).foregroundStyle(
                .secondary)
        }
        // The icon's meaning is spoken too, so a refused call never reads like an allowed one; read as text, not as
        // an unknown element (QA F-M13-5).
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(
            [
                record.displayTool, AuditRow.title(record.decision), record.displayClientName,
                record.displayNamespace, record.timestamp.formatted(.dateTime.hour().minute().second()),
            ].compactMap { $0 }.joined(separator: ", "))
    }

    static func durationText(_ milliseconds: Int64) -> String {
        ElapsedTime.format(.milliseconds(milliseconds))
    }

    static func symbol(_ decision: AuditDecision) -> String {
        switch decision {
        case .allowed: "checkmark.circle"
        case .confirmed: "checkmark.seal"
        case .deniedByPolicy: "hand.raised"
        case .rejectedByUser: "xmark.circle"
        case .timeout: "clock.badge.xmark"
        case .cancelled: "minus.circle"
        case .error: "exclamationmark.triangle"
        case .interrupted: "exclamationmark.circle"
        }
    }

    static func color(_ decision: AuditDecision) -> Color {
        switch decision {
        case .allowed, .confirmed: .green
        case .deniedByPolicy, .rejectedByUser, .timeout, .interrupted: .orange
        case .cancelled: .secondary
        case .error: .red
        }
    }

    static func title(_ decision: AuditDecision) -> String {
        switch decision {
        case .allowed: String(localized: "agents.allowed", defaultValue: "Allowed")
        case .confirmed: String(localized: "agents.confirmed", defaultValue: "Confirmed")
        case .deniedByPolicy: String(localized: "agents.deniedByPolicy", defaultValue: "Denied by policy")
        case .rejectedByUser: String(localized: "agents.rejected", defaultValue: "Rejected")
        case .timeout: String(localized: "agents.timedOut", defaultValue: "Timed out")
        case .cancelled: String(localized: "agents.cancelled", defaultValue: "Cancelled")
        case .error: String(localized: "agents.error", defaultValue: "Error")
        // A change that was stopped partway may have happened in part: never shown as a plain cancel.
        case .interrupted: String(localized: "agents.cancelledWhileRunning", defaultValue: "Cancelled while running")
        }
    }
}

// MARK: - Agent Activity window (MCP-41)

public struct AuditLogWindow: View {
    @Bindable var model: AuditLogModel

    public init(model: AuditLogModel) { self.model = model }

    /// Wide enough for the columns' ideal widths and the ~17 pt the table adds around each: at 900 pt, Connection,
    /// Tool and Decision were cut off (visual review 25a).
    static let defaultSize = CGSize(width: 1_100, height: 520)

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Spacing.s) {
                SearchField(
                    text: $model.clientFilter, systemImage: "line.3.horizontal.decrease.circle",
                    clearLabel: String(localized: "documents.clearFilter", defaultValue: "Clear Filter")
                ) {
                    TextField(String(localized: "agents.client", defaultValue: "Client"), text: $model.clientFilter)
                        .help(String(localized: "agents.clientFilterHelp", defaultValue: "Part of a client's name"))
                        // The placeholder isn't read as a name (QA F-M13-3).
                        .accessibilityLabel(
                            String(localized: "agents.clientFilterLabel", defaultValue: "Filter by client"))
                }
                .frame(width: AgentsLayout.clientFieldWidth)
                Menu(String(localized: "agents.decisions", defaultValue: "Decisions")) {
                    ForEach(AuditDecision.allCases, id: \.self) { decision in
                        Toggle(
                            AuditRow.title(decision),
                            isOn: Binding(
                                get: { model.decisionFilter.contains(decision) },
                                set: { model.setDecision(decision, shown: $0) }))
                    }
                }
                .fixedSize()
                .help(
                    String(
                        localized: "agents.decisionsHelp",
                        defaultValue: "Show only calls that were allowed, refused, cancelled or failed"))
                Picker(
                    String(localized: "agents.connection", defaultValue: "Connection"),
                    selection: $model.connectionFilter
                ) {
                    Text(String(localized: "agents.allConnections", defaultValue: "All Connections")).tag(UUID?.none)
                    ForEach(model.connections, id: \.id) { connection in
                        Text(connection.name).tag(UUID?.some(connection.id))
                    }
                }
                .labelsHidden()
                .fixedSize()
                .help(
                    String(localized: "agents.showCallsOnOneConnection", defaultValue: "Show calls on one connection"))
                Picker(String(localized: "agents.period", defaultValue: "Period"), selection: $model.period) {
                    ForEach(AuditLogModel.Period.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .help(String(localized: "agents.showRecentCalls", defaultValue: "Show calls from a recent period"))
                Spacer()
                if let exportProblem = model.exportProblem {
                    Text(exportProblem).foregroundStyle(.red).font(.callout)
                }
                Button(String(localized: "agents.exportCsv", defaultValue: "Export CSV…")) { exportCSV() }
                    .help(
                        String(
                            localized: "agents.exportCsvHelp",
                            defaultValue: "Save the calls shown, with every column, as a CSV file"))
            }
            .padding(Spacing.s)
            // No Divider here: the table header draws its own edge, and a second line reads as a black bar.
            Table(model.records.value ?? [], selection: $model.selection) {
                TableColumn(String(localized: "agents.time", defaultValue: "Time")) { record in
                    Text(record.timestamp, format: .dateTime.month().day().hour().minute().second())
                        .monospacedDigit()
                        .lineLimit(1)
                        .help(record.timestamp.formatted(date: .complete, time: .complete))
                }
                // Wide enough for the time of day at the window's minimum width (QA 2026-11-16 B9: "Nov 16 at
                // 19:0…"); the name columns are the ones that give way, and they have tooltips.
                .width(min: 160, ideal: 160)
                TableColumn(String(localized: "agents.client", defaultValue: "Client")) { record in
                    Text(record.displayClientName).lineLimit(1).truncationMode(.tail).help(record.displayClientName)
                }
                .width(min: 70, ideal: 110)
                TableColumn(String(localized: "agents.connection", defaultValue: "Connection")) { record in
                    let name = model.connectionName(record.connectionID)
                    Text(name).lineLimit(1).truncationMode(.middle).help(name)
                }
                .width(min: 80, ideal: 140)
                TableColumn(String(localized: "agents.tool", defaultValue: "Tool")) { record in
                    Text(record.displayTool).font(Typography.data()).lineLimit(1).truncationMode(.tail)
                        .help(record.displayTool)
                }
                // Room for the longest tool names ("open_query_in_builder") in the data font.
                .width(min: 90, ideal: 160)
                TableColumn(String(localized: "agents.namespace", defaultValue: "Namespace")) { record in
                    let namespace = record.displayNamespace ?? "—"
                    Text(namespace).font(Typography.data()).lineLimit(1).truncationMode(.middle).help(namespace)
                }
                .width(min: 70, ideal: 130)
                TableColumn(String(localized: "agents.decision", defaultValue: "Decision")) { record in
                    Label(AuditRow.title(record.decision), systemImage: AuditRow.symbol(record.decision))
                        .foregroundStyle(AuditRow.color(record.decision))
                        .lineLimit(1)
                        .help(AuditRow.title(record.decision))
                }
                .width(min: 100, ideal: 130)
                TableColumn(String(localized: "agents.items", defaultValue: "Items")) {
                    Text($0.itemCount.map(String.init) ?? "—").monospacedDigit()
                }
                .width(50)
                TableColumn(String(localized: "agents.duration", defaultValue: "Duration")) {
                    // "18.6 s", as the status lines say it (QA F-M13-5: "18.648 ms" read as 18 ms).
                    Text(AuditRow.durationText($0.durationMilliseconds)).monospacedDigit()
                }
                .width(70)
            }
            .overlay {
                if model.records.value?.isEmpty == true {
                    ContentUnavailableView(
                        model.isFiltered
                            ? String(localized: "agents.noMatchingRequests", defaultValue: "No Matching Requests")
                            : String(localized: "agents.noAgentActivity", defaultValue: "No Agent Activity"),
                        systemImage: "list.bullet.rectangle")
                }
            }
            if let id = model.selection, let record = model.records.value?.first(where: { $0.id == id }) {
                Divider()
                ScrollView {
                    Text(
                        record.displayArguments
                            ?? String(localized: "agents.noArgumentsRecorded", defaultValue: "No arguments recorded.")
                    )
                    .font(Typography.data())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Spacing.s)
                }
                .frame(height: AgentsLayout.detailHeight)
            }
        }
        .frame(minWidth: 900, minHeight: 420)
        // Live (MCP-41): each filter change reloads, after a quick pause that lets typing in Client settle (the task
        // is replaced, and so cancelled, by the next change).
        .task(id: model.filters) {
            if model.records.value != nil { try? await Task.sleep(for: .milliseconds(200)) }
            guard !Task.isCancelled else { return }
            await model.reload()
        }
        // Agents' new calls reload it too, at a steady pace: a flood of calls can't keep postponing the list.
        .task { await model.followNewRecords() }
        .accessibilityContainer(
            AXID.Agents.auditWindow, label: String(localized: "agents.agentActivity", defaultValue: "Agent Activity"))
    }

    private func exportCSV() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "tallhorn-agent-activity.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.begin { response in
            if response == .OK, let url = panel.url { Task { await model.exportCSV(to: url) } }
        }
    }
}
