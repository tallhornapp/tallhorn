import BisonAXID
import BisonFeatures
import SuiteDesign
import SwiftUI

/// The strip that answers Check for Updates… (UPD-01) and asks about daily checks (UPD-02), at the top of the detail
/// column under the paused-agent strip. There is none while the model has nothing to say.
///
/// Its text wraps and is never cut off. No button takes Return or Escape, Check Daily included: those belong to what
/// the person is typing in the window below, and must never agree to anything.
struct UpdateBanner: View {
    let updates: UpdatesModel

    /// What agreeing to daily checks means for the person's privacy, in the same words wherever they can agree.
    static var dailyCheckExplanation: String {
        String(
            localized: "updates.dailyCheckExplanation",
            defaultValue:
                "Tallhorn asks tallhorn.app for the newest version number and sends nothing about you or your data. Cloudflare and GitHub, which serve the answer, see your IP address."
        )
    }

    var body: some View {
        switch updates.notice {
        case nil:
            EmptyView()
        case .question:
            UpdateStrip(
                symbol: "questionmark.circle.fill", tint: .accentColor,
                title: String(localized: "updates.question", defaultValue: "Check for new versions once a day?"),
                message: Self.dailyCheckExplanation
            ) {
                Button(String(localized: "updates.dontCheck", defaultValue: "Don't Check")) {
                    updates.answer(checkDaily: false)
                }
                .accessibilityIdentifier(AXID.Updates.dontCheck)
                Button(String(localized: "updates.checkDaily", defaultValue: "Check Daily")) {
                    updates.answer(checkDaily: true)
                }
                // The button beside it is bordered, and glass isn't for a strip that doesn't float.
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier(AXID.Updates.checkDaily)
            }
        case .checking:
            UpdateStrip(title: String(localized: "updates.checking", defaultValue: "Checking for a new version…")) {
                Button(String(localized: "common.cancel", defaultValue: "Cancel"), action: updates.cancelCheck)
                    .accessibilityIdentifier(AXID.Updates.cancel)
            }
        case .available(let version):
            UpdateStrip(
                symbol: "arrow.down.circle.fill", tint: .accentColor,
                title: String(
                    localized: "updates.available", defaultValue: "Tallhorn \(version.description) is available"),
                message: String(
                    localized: "updates.availableMessage",
                    defaultValue:
                        "You have \(currentVersion). Download it, quit Tallhorn, then replace the app in your Applications folder."
                )
            ) {
                Button(String(localized: "updates.later", defaultValue: "Later"), action: updates.later)
                    .accessibilityIdentifier(AXID.Updates.later)
                Button(String(localized: "updates.download", defaultValue: "Download…"), action: updates.download)
                    .accessibilityIdentifier(AXID.Updates.download)
            }
        case .newest:
            UpdateStrip(
                symbol: "checkmark.circle.fill", tint: .green,
                title: String(
                    localized: "updates.newest", defaultValue: "Tallhorn \(currentVersion) is the newest version")
            ) {
                dismissButton
            }
        case .needsNewerSystem(let version, let minimum):
            UpdateStrip(
                symbol: "info.circle.fill", tint: .secondary,
                title: String(
                    localized: "updates.needsNewerSystem",
                    defaultValue: "Tallhorn \(version.description) needs macOS \(minimum.description) or later"),
                message: String(localized: "updates.youHave", defaultValue: "You have \(currentVersion).")
            ) {
                dismissButton
            }
        case .failed:
            UpdateStrip(
                symbol: "exclamationmark.triangle.fill", tint: .yellow,
                title: String(localized: "updates.failed", defaultValue: "Couldn't check for a new version"),
                message: String(
                    localized: "updates.failedMessage", defaultValue: "Check your network, then try again.")
            ) {
                Button(String(localized: "common.tryAgain", defaultValue: "Try Again")) {
                    Task { await updates.tryAgain() }
                }
                .disabled(updates.isChecking)
                .accessibilityIdentifier(AXID.Updates.tryAgain)
                dismissButton
            }
        }
    }

    /// As text, so a number never gets a language's own digits or separators.
    private var currentVersion: String { updates.currentVersion.description }

    private var dismissButton: some View {
        Button(String(localized: "common.dismiss", defaultValue: "Dismiss"), action: updates.dismiss)
            .accessibilityIdentifier(AXID.Updates.dismiss)
    }
}

/// One strip: a symbol, a bold sentence with more under it, and the buttons. The text gives way to the buttons and
/// takes as many lines as it needs.
private struct UpdateStrip<Buttons: View>: View {
    /// Nil while the app waits for an answer: a spinner is there instead, and the sentence isn't bold.
    var symbol: String?
    var tint: Color = .secondary
    let title: String
    var message: String?
    @ViewBuilder let buttons: Buttons

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            Group {
                if let symbol { Image(systemName: symbol).foregroundStyle(tint) } else { WaitingMark() }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(title).font(symbol == nil ? .body : .headline)
                if let message { Text(message).foregroundStyle(.secondary) }
            }
            // No vertical `fixedSize` here: the split view would measure the text in a very narrow column, take that
            // height as the window's minimum, and push its own top and bottom out of the window.
            .frame(maxWidth: .infinity, alignment: .leading)
            buttons.fixedSize()
        }
        .controlSize(.small)
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, Spacing.s)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityContainer(AXID.Updates.banner, label: title)
    }
}

/// A small spinner or, with Reduce Motion, a symbol that stands still.
private struct WaitingMark: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.secondary)
        } else {
            // Over a symbol that only takes up its space: a spinner has no baseline to line the text up with.
            Image(systemName: "circle.fill").hidden().overlay { ProgressView().fixedSize() }
        }
    }
}
