import BisonAXID
import SuiteDesign
import SwiftUI

/// Asked before agents are turned on (MCP-01): what agents get, where it goes from there, and what keeps them in
/// check. Data an agent reads leaves Bison for the AI app and the AI service behind it, so App Review requires saying
/// so and getting explicit permission first (guideline 5.1.2(i)). Like the host key prompt, Return doesn't allow:
/// the user picks the button.
struct AgentsConsentSheet: View {
    let allow: () -> Void
    let cancel: () -> Void

    static var title: String {
        String(localized: "agentsConsent.title", defaultValue: "Allow AI agents to use Tallhorn?")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.l) {
            HStack(alignment: .top, spacing: Spacing.m) {
                Image(systemName: "sparkles")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Spacing.s) {
                    Text(Self.title).font(.headline)
                    Text(
                        String(
                            localized: "agentsConsent.whoConnects",
                            defaultValue:
                                "AI apps on this Mac, such as Claude, Cursor or VS Code, can then connect to Tallhorn and work with the connections you allow."
                        ))
                    Text(
                        String(
                            localized: "agentsConsent.whereDataGoes",
                            defaultValue:
                                "What an agent reads goes to that AI app, which may send it to its AI provider, for example Anthropic or OpenAI. That includes connection, database and field names, documents and query results, what you have open or selected in Tallhorn, and your saved queries and dashboards. Tallhorn itself sends nothing to its developer."
                        ))
                    Text(
                        String(
                            localized: "agentsConsent.controls",
                            defaultValue:
                                "New connections are Blocked until you choose what agents may do in Connection ▸ Edit ▸ Agents. Fields matching your redaction patterns stay hidden. Writes to your databases ask for your approval as set in this pane; agents can also save queries and change dashboards without asking."
                        ))
                    Text(
                        String(
                            localized: "agentsConsent.notifications",
                            defaultValue:
                                "Tallhorn then asks to show notifications, so you see an agent's requests while Tallhorn is in the background. You can turn agent access off here at any time."
                        )
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    LegalLinks()
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(String(localized: "common.cancel", defaultValue: "Cancel"), action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier(AXID.Agents.consentCancel)
                Button(String(localized: "agentsConsent.allow", defaultValue: "Allow AI Agents"), action: allow)
                    .accessibilityIdentifier(AXID.Agents.consentAllow)
            }
        }
        .padding(Spacing.windowMargin)
        .frame(width: 480)
        .accessibilityContainer(AXID.Agents.consentSheet, label: Self.title)
    }
}
