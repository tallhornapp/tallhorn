import BisonAXID
import SwiftUI

extension View {
    /// Marks a region for both VoiceOver and UI tests: a containing group with a spoken label and an identifier.
    /// Use instead of a bare `.accessibilityIdentifier` on containers, which would leak to every child.
    func accessibilityContainer(_ identifier: String, label: String) -> some View {
        accessibilityElement(children: .contain)
            .accessibilityLabel(label)
            .accessibilityIdentifier(identifier)
    }
}
