import AppKit
import MCPPolicy
import SuiteDesign
import SwiftUI

/// The approval card: a notification-like layout with who asks for what, its context, the full operation and the
/// answer buttons, on a floating glass card. Neither Deny nor Allow Once is the default button, so Return never
/// approves; Esc and the card's ✕ deny.
public struct ApprovalPanelView: View {
    public static let width: CGFloat = 420
    static let operationMaxHeight: CGFloat = 160
    static let iconSize: CGFloat = 36
    static let cornerRadius: CGFloat = 6
    /// The card's corners, as macOS draws notifications.
    static let cardCornerRadius: CGFloat = 18
    static let padding = Spacing.l

    let model: ApprovalPanelModel
    let icon: NSImage
    let chrome: ChromeStyle

    @FocusState private var focusedChoice: ApprovalChoice?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// - Parameter chrome: the card's background; `.automatic` is Liquid Glass on macOS 26 and a material before.
    public init(model: ApprovalPanelModel, icon: NSImage, chrome: ChromeStyle = .automatic) {
        self.model = model
        self.icon = icon
        self.chrome = chrome
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            header
            if hasContextRows { contextRows }
            if let detail = model.request.detail, !detail.isEmpty { operation(detail) }
            footer
        }
        .padding(Self.padding)
        .frame(width: Self.width, alignment: .leading)
        .floatingCardBackground(cornerRadius: Self.cardCornerRadius, style: chrome)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.request.title)
        .identifier(model.configuration.identifiers.panel)
        // Keyboard focus starts on Deny so Space or a stray keypress can never approve.
        .defaultFocus($focusedChoice, .deny)
    }

    private var subjectLabel: String { model.request.subjectLabel ?? model.configuration.subjectLabel }

    private var header: some View {
        HStack(alignment: .top, spacing: Spacing.m) {
            Image(nsImage: icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: Self.iconSize, height: Self.iconSize)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(model.configuration.windowTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(model.request.title)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                clientLine
                // Always: besides what the rows say, a summary carries the request's warnings ("can't be undone",
                // "another dashboard's file looks the same", "it goes for everyone who syncs the folder").
                Text(model.request.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, Spacing.xxs)
            }
            Spacer(minLength: 0)
            closeButton
        }
    }

    /// The ✕ a notification has: here it denies, which is always safe, so it's never disarmed.
    private var closeButton: some View {
        Button {
            model.choose(.deny)
        } label: {
            Image(systemName: "xmark")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .background(.fill.tertiary, in: .circle)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .help(ApprovalChoice.deny.title)
        .accessibilityLabel(ApprovalChoice.deny.title)
        .accessibilityHint(Self.hint(for: .deny))
    }

    private var clientLine: some View {
        HStack(spacing: Spacing.s) {
            Text(String(localized: "suite.approvalPanel.requestedBy", defaultValue: "Requested by \(model.clientName)"))
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.clientName)
            if !model.principal.isVerified {
                TagView(
                    text: String(localized: "suite.approvalPanel.unverified", defaultValue: "Unverified"),
                    tone: .neutral
                )
                .help(
                    String(
                        localized: "suite.approvalPanel.theClientReportedThis",
                        defaultValue: "The client reported this name itself. It can’t be verified."))
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var hasContextRows: Bool {
        model.request.subject != nil || model.request.location != nil || model.request.impact != nil
    }

    private var contextRows: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Spacing.m, verticalSpacing: Spacing.s) {
            if let subject = model.request.subject {
                GridRow {
                    rowLabel(subjectLabel)
                    HStack(spacing: Spacing.s) {
                        Text(subject).lineLimit(1).truncationMode(.middle).help(subject)
                        if let tag = model.request.subjectTag { TagView(text: tag.text, tone: tag.tone) }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(
                        [subjectLabel, subject, model.request.subjectTag?.text]
                            .compactMap(\.self).joined(separator: ", "))
                }
            }
            if let location = model.request.location {
                row(model.request.locationLabel ?? model.configuration.locationLabel, value: location, monospaced: true)
            }
            if let impact = model.request.impact {
                row(model.configuration.impactLabel, value: impact, monospaced: false)
            }
        }
        .padding(.leading, Self.iconSize + Spacing.m)
    }

    private func rowLabel(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .gridColumnAlignment(.trailing)
            .accessibilityHidden(true)
    }

    private func row(_ label: String, value: String, monospaced: Bool) -> some View {
        GridRow {
            rowLabel(label)
            Text(value)
                .font(monospaced ? Typography.data() : .body)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .readAsText("\(label), \(value)")
                .help(value)
        }
    }

    private func operation(_ detail: String) -> some View {
        // Short operations show in full; long ones scroll inside a box of at most `operationMaxHeight`.
        ScrollView(.vertical) { operationText(detail) }
            .frame(height: Self.operationHeight(for: detail))
            .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: Self.cornerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: Self.cornerRadius).strokeBorder(Color(nsColor: .separatorColor))
            }
            // A group named "Operation" around the text itself, which VoiceOver reads: as one combined element its
            // value wasn't passed on, so what was being allowed went unread (QA F-M13-2).
            .accessibilityElement(children: .contain)
            .accessibilityLabel(String(localized: "suite.approvalPanel.operation", defaultValue: "Operation"))
            .identifier(model.configuration.identifiers.operation)
    }

    /// Height of the operation box: the wrapped text's height, capped. Measured with the same font and
    /// width as the view, so the panel's size is stable before it is shown.
    static func operationHeight(for detail: String) -> CGFloat {
        // Anything longer than this overflows the cap anyway; don't measure megabytes.
        let sample = (detail as NSString).length > 4_000 ? (detail as NSString).substring(to: 4_000) : detail
        let textWidth = width - 2 * padding - 2 * Spacing.s
        let bounds = (sample as NSString).boundingRect(
            with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: Typography.dataNSFont()])
        return min(operationMaxHeight, bounds.height.rounded(.up) + 2 * Spacing.s)
    }

    private func operationText(_ detail: String) -> some View {
        Text(detail)
            .font(Typography.data())
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(Spacing.s)
            .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var countdown: some View {
        Label {
            Text(
                String(
                    localized: "suite.approvalPanel.deniesAutomaticallyIn",
                    defaultValue: "Denies automatically in \(model.remainingText)")
            )
            .monospacedDigit()
            .contentTransition(reduceMotion ? .identity : .numericText(countsDown: true))
        } icon: {
            Image(systemName: "timer").symbolRenderingMode(.hierarchical)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.remainingAccessibilityText)
        .accessibilityAddTraits(.updatesFrequently)
        .identifier(model.configuration.identifiers.countdown)
    }

    private var footer: some View {
        VStack(alignment: .trailing, spacing: Spacing.m) {
            // Grants are secondary: their own row, so the Deny/Allow Once pair stays put.
            if !model.grantChoices.isEmpty {
                HStack(spacing: Spacing.s) {
                    ForEach(model.grantChoices, id: \.self) { choice in
                        choiceButton(choice, identifier: grantIdentifier(choice))
                    }
                }
            }
            HStack(spacing: Spacing.s) {
                countdown
                Spacer(minLength: Spacing.s)
                choiceButton(.deny, identifier: model.configuration.identifiers.deny)
                    .keyboardShortcut(.cancelAction)
                // Red for a request that discards something, as Bison's other destructive buttons, and still never the
                // default (QA F-M22-2).
                choiceButton(.allowOnce, identifier: model.configuration.identifiers.allowOnce)
                    .destructiveLabel(model.request.isDestructive)
            }
            if model.waitingBehind > 0 {
                Text(Self.waitingText(model.waitingBehind))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .controlSize(.regular)
        .padding(.top, Spacing.xxs)
    }

    /// "2 more requests waiting": they show one at a time, once this one is answered.
    static func waitingText(_ count: Int) -> String {
        String(
            AttributedString(
                localized: "suite.approvalPanel.moreWaiting",
                defaultValue: "^[\(count) more request](inflect: true) waiting"
            ).characters)
    }

    private func grantIdentifier(_ choice: ApprovalChoice) -> String? {
        choice == .allowForSession
            ? model.configuration.identifiers.allowForSession : model.configuration.identifiers.allowTemporarily
    }

    private func choiceButton(_ choice: ApprovalChoice, identifier: String?) -> some View {
        Button(choice.title, role: choice == .allowOnce && model.request.isDestructive ? .destructive : nil) {
            model.choose(choice)
        }
        .disabled(!model.isArmed && choice != .deny)
        .focused($focusedChoice, equals: choice)
        .accessibilityHint(Self.hint(for: choice))
        .identifier(identifier)
    }

    static func hint(for choice: ApprovalChoice) -> String {
        switch choice {
        case .deny: String(localized: "suite.approvalPanel.refusesTheRequest", defaultValue: "Refuses the request.")
        case .allowOnce:
            String(
                localized: "suite.approvalPanel.letsTheClientRun",
                defaultValue: "Lets the client run this operation once.")
        case .allowTemporarily, .allowForSession:
            String(
                localized: "suite.approvalPanel.letsTheClientRunSimilar",
                defaultValue: "Lets the client run similar operations without asking again.")
        }
    }
}

/// A compact capsule tag that pairs text with a tone color.
struct TagView: View {
    let text: String
    let tone: ConfirmationRequest.Tag.Tone

    var body: some View {
        let tint = tone.color
        Text(text.uppercased())
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, Spacing.xs + 2)
            .padding(.vertical, Spacing.xxs)
            .background(tint.opacity(0.15), in: .capsule)
            .fixedSize()
            .accessibilityLabel(text)
    }
}

extension ConfirmationRequest.Tag.Tone {
    /// System color for the tone; `custom` renders the app's sRGB color as given.
    var color: Color {
        switch self {
        case .neutral: .secondary
        case .positive: .green
        case .caution: .orange
        case .critical: .red
        case .custom(let red, let green, let blue): Color(.sRGB, red: red, green: green, blue: blue)
        }
    }
}

extension View {
    /// Sets an accessibility identifier only when the app provided one.
    @ViewBuilder
    func identifier(_ identifier: String?) -> some View {
        if let identifier { accessibilityIdentifier(identifier) } else { self }
    }
}
