import BisonAXID
import BisonDomain
import BisonFeatures
import SuiteDesign
import SwiftUI

/// A thin colored bar for production, staging and development connections (CONN-08). Never floods the window.
struct EnvironmentBar: View {
    let profile: ConnectionProfile?

    var body: some View {
        if let profile, profile.environment != .none {
            Rectangle()
                .fill(DeploymentEnvironment(profile.environment).tint ?? .clear)
                .frame(height: 3)
                .accessibilityElement()
                .accessibilityLabel(
                    String(
                        localized: "environmentBar.connection", defaultValue: "\(profile.environment.title) connection")
                )
                .accessibilityIdentifier(AXID.Main.environmentBar)
        }
    }
}
