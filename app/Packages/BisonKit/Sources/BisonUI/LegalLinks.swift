import AppKit
import BisonAXID
import BisonFeatures
import SuiteDesign
import SwiftUI

/// The privacy policy and terms of use on Bison's website, side by side: "Privacy Policy · Terms of Use". Shown where
/// someone decides what happens to their data (the agents' consent sheet); the Help menu, the About panel and
/// Settings ▸ Privacy link the same pages.
struct LegalLinks: View {
    static var privacyPolicyTitle: String {
        String(localized: "bisonScenes.privacyPolicy", defaultValue: "Privacy Policy")
    }

    static var termsOfUseTitle: String {
        String(localized: "bisonScenes.termsOfUse", defaultValue: "Terms of Use")
    }

    var body: some View {
        HStack(spacing: Spacing.xs) {
            if let privacy = BisonLinks.privacyPolicy {
                Link(Self.privacyPolicyTitle, destination: privacy)
                    .accessibilityIdentifier(AXID.Legal.privacyPolicy)
            }
            Text(verbatim: "·").foregroundStyle(.secondary).accessibilityHidden(true)
            if let terms = BisonLinks.termsOfUse {
                Link(Self.termsOfUseTitle, destination: terms)
                    .accessibilityIdentifier(AXID.Legal.termsOfUse)
            }
        }
        .font(.callout)
    }
}

/// Bison ▸ About Bison: AppKit's standard panel (icon, name, version, copyright), with the privacy policy and terms of
/// use as links under it, where Mac users look for them.
enum AboutPanel {
    /// "Privacy Policy · Terms of Use", centered, each a link to its page.
    static func credits() -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .paragraphStyle: paragraph,
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let credits = NSMutableAttributedString()
        let links = [
            (LegalLinks.privacyPolicyTitle, BisonLinks.privacyPolicy),
            (LegalLinks.termsOfUseTitle, BisonLinks.termsOfUse),
        ]
        for (title, url) in links {
            guard let url else { continue }
            if credits.length > 0 { credits.append(NSAttributedString(string: "  ·  ", attributes: base)) }
            var attributes = base
            attributes[.link] = url
            credits.append(NSAttributedString(string: title, attributes: attributes))
        }
        return credits
    }

    static func show() {
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits()])
    }
}
