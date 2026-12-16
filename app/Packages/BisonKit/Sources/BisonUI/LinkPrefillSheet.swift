import BisonAXID
import BisonFeatures
import SuiteDesign
import SwiftUI

/// Confirms a `tallhorn://query` or `tallhorn://pipeline` link before filling it in (MCP-15). Links never run anything.
struct LinkPrefillSheet: View {
    let pending: PendingLink
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Text(String(localized: "linkPrefillSheet.fillInAQuery", defaultValue: "Fill In a Query from a Link?")).font(
                .headline)
            Text(
                String(
                    localized:
                        "linkPrefillSheet.aLinkWantsTo",
                    defaultValue:
                        "A link wants to fill in this query on \(pending.destination). Tallhorn won't run it; you can review and run it yourself."
                )
            )
            .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(pending.text)
                    .font(Typography.data())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Spacing.s)
            }
            .frame(minHeight: 80, maxHeight: 240)
            .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 6))
            .accessibilityIdentifier(AXID.Link.text)
            if pending.mentionsServerSideJavaScript {
                Label(
                    String(
                        localized: "linkPrefillSheet.thisQueryContainsJavascript",
                        defaultValue: "This query contains JavaScript that would run on the server when you run it."),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button(String(localized: "common.cancel", defaultValue: "Cancel"), role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "linkPrefillSheet.fillIn", defaultValue: "Fill In"), action: confirm)
                    .accessibilityIdentifier(AXID.Link.fillIn)
            }
        }
        .padding(Spacing.xl)
        .frame(width: 520)
        .accessibilityContainer(
            AXID.Link.sheet,
            label: String(localized: "linkPrefillSheet.fillInAQueryFrom", defaultValue: "Fill In a Query from a Link"))
    }
}
