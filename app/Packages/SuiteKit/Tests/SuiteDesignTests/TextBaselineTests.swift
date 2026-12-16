import AppKit
import SuiteDesign
import SwiftUI
import Testing

/// The first baseline AppKit reads from a hosted SwiftUI row (what a sidebar lines its disclosure chevron up with), and
/// the row's height.
@MainActor
private func firstBaseline(_ view: some View) -> (baseline: CGFloat, height: CGFloat) {
    let host = NSHostingView(rootView: view.frame(width: 240))
    host.frame.size = host.fittingSize
    host.layoutSubtreeIfNeeded()
    return (host.firstBaselineOffsetFromTop, host.fittingSize.height)
}

@MainActor
@Test("an accessory left out of the text baseline keeps a row's baseline on its text")
func accessoryKeepsTheTextBaseline() {
    let text = firstBaseline(
        HStack {
            Text(verbatim: "Sample")
            Spacer()
        })
    let dot = Image(systemName: "circle.fill").font(.system(size: 6))
    // Why it's needed: the stack reports the small symbol's own baseline, above the text's.
    #expect(
        firstBaseline(
            HStack {
                Text(verbatim: "Sample")
                Spacer()
                dot
            }
        ).baseline < text.baseline - 1)

    let kept = firstBaseline(
        HStack {
            Text(verbatim: "Sample")
            Spacer()
            dot.excludedFromFirstTextBaseline()
        })
    #expect(kept.height == text.height)
    #expect(abs(kept.baseline - text.baseline) < 0.01)

    // A taller accessory makes the row taller; the text, centered in it, still gives the baseline.
    let badge = Text(verbatim: "PRODUCTION").font(.caption2).padding(.vertical, 4)
    let tall = firstBaseline(
        HStack {
            Text(verbatim: "Sample")
            Spacer()
            badge.excludedFromFirstTextBaseline()
        })
    #expect(tall.height > text.height)
    #expect(abs(tall.baseline - (text.baseline + (tall.height - text.height) / 2)) < 0.01)
}
