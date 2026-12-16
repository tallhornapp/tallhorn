import BisonAXID
import BisonDomain
import BisonFeatures
import SuiteDesign
import SwiftUI

/// Asks whether to trust an SSH server's host key, the first time Bison connects to that server (CONN-16). Like the
/// agent approval panel, Cancel answers Esc and nothing answers Return, so a key is never trusted by reflex.
struct HostKeyPromptSheet: View {
    let prompt: HostKeyPrompt
    let answer: (Bool) -> Void

    /// The server, an IPv6 address in brackets so it never reads as a port.
    private var server: String { prompt.key.displayServer }

    private var title: String {
        String(localized: "hostKeyPrompt.title", defaultValue: "Trust the SSH server “\(server)”?")
    }

    /// Why Bison asks: a server it trusts no key for (new, or one whose key was forgotten: QA F-M3-1, which was told
    /// Bison had never connected to it), or one other than the server it trusted a key for before.
    private var message: String {
        guard let previous = prompt.previous else {
            return String(
                localized: "hostKeyPrompt.message",
                defaultValue:
                    "“\(prompt.connection)” goes through this SSH server, and Tallhorn doesn't trust a key for it yet. Check that its key is the one your server's administrator gave you."
            )
        }
        return String(
            localized: "hostKeyPrompt.messageOtherServer",
            defaultValue:
                "“\(prompt.connection)” goes through this SSH server. Tallhorn trusted a key for \(previous.display) before; this is \(prompt.key.display). Check that its key is the one your server's administrator gave you."
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.l) {
            HStack(alignment: .top, spacing: Spacing.m) {
                Image(systemName: "key.horizontal")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(title).font(.headline)
                    Text(message)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: Spacing.m, verticalSpacing: Spacing.s) {
                row(String(localized: "hostKeyPrompt.server", defaultValue: "Server"), value: server)
                row(String(localized: "hostKeyPrompt.keyType", defaultValue: "Key Type"), value: prompt.key.keyType)
                row(
                    String(localized: "hostKeyPrompt.fingerprint", defaultValue: "Fingerprint"),
                    value: prompt.key.fingerprint, identifier: AXID.HostKeyPrompt.fingerprint)
            }
            .padding(Spacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: Radius.card))
            Text(
                String(
                    localized: "hostKeyPrompt.remembered",
                    defaultValue:
                        "Tallhorn remembers this key, and refuses to connect if the server ever shows a different one.")
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(String(localized: "common.cancel", defaultValue: "Cancel")) { answer(false) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier(AXID.HostKeyPrompt.cancel)
                Button(String(localized: "hostKeyPrompt.trust", defaultValue: "Trust and Connect")) { answer(true) }
                    .accessibilityIdentifier(AXID.HostKeyPrompt.trust)
            }
        }
        .padding(Spacing.windowMargin)
        // Wide enough for a SHA-256 fingerprint on one line, as people compare it with the one they were given.
        .frame(width: 560)
        .accessibilityContainer(AXID.HostKeyPrompt.sheet, label: title)
    }

    private func row(_ label: String, value: String, identifier: String? = nil) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            // A fingerprint is compared character by character, so it stays on one line (it always fits); a long server
            // name may wrap.
            let text = Text(verbatim: value)
                .font(Typography.data())
                .textSelection(.enabled)
                .fixedSize(horizontal: identifier == AXID.HostKeyPrompt.fingerprint, vertical: true)
            if let identifier { text.accessibilityIdentifier(identifier) } else { text }
        }
    }
}
