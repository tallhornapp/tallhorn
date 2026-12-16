import SwiftUI

extension View {
    /// What VoiceOver reads for selectable text, when that's more than the text itself ("File, orders.json").
    ///
    /// Use this after `.textSelection(.enabled)` instead of `accessibilityLabel`: macOS 27 draws selectable text in a
    /// view of its own, which drops the label and reads the bare text.
    public func readAsText(_ label: String) -> some View {
        accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isStaticText)
    }

    /// Text people can select, inside something with a context menu of its own.
    ///
    /// Not selectable on macOS 27, where a right-click on selectable text opens the system's text menu in place of the
    /// one around it.
    @ViewBuilder public func selectableUnderItsMenu() -> some View {
        if #available(macOS 27, *) { self } else { textSelection(.enabled) }
    }
}
