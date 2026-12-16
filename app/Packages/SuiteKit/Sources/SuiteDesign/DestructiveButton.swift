import SwiftUI

extension View {
    /// A button that destroys something, drawn with a red label as AppKit draws a button with `hasDestructiveAction`.
    /// SwiftUI's `.destructive` role colors buttons only in alerts, dialogs and menus, and `.tint` only prominent
    /// ones, so a plain bordered button with them still looked like any other.
    @ViewBuilder
    public func destructiveLabel(_ isDestructive: Bool = true) -> some View {
        if isDestructive { foregroundStyle(.red) } else { self }
    }
}
