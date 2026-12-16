import SwiftUI

/// Further down than any text beside an accessory can be.
private let belowAnyText: CGFloat = 10_000

extension View {
    /// Leaves an accessory out of its stack's first text baseline, so the stack keeps the baseline of the text beside it.
    ///
    /// A stack reports the topmost first baseline of its children, and a view without text has one too: its bottom, or
    /// its own (a symbol's font baseline, a control's). A small accessory beside a label (a status dot, a lock, a badge)
    /// then lifts the row's baseline above the label's, and a sidebar, which lines its disclosure chevron up with the
    /// row's first baseline, draws the chevron that much too high.
    ///
    /// Only for accessories next to text in a stack aligned on `.center`, `.top` or `.bottom`. Never on a stack's only
    /// content (the stack's baseline would be far below it), and never in a `.firstTextBaseline`-aligned stack or grid:
    /// there the view moves 10,000 pt up and the container grows by as much.
    public func excludedFromFirstTextBaseline() -> some View {
        alignmentGuide(.firstTextBaseline) { $0.height + belowAnyText }
    }
}
