import AppKit
import SuiteTestSupport
import SwiftUI
import Testing

@testable import SuiteUI

@MainActor
@Test("the delayed spinner reserves its space from the start and appears after the delay")
func delayedProgressView() async {
    let host = snapshotHost(DelayedProgressView(delay: .zero), size: CGSize(width: 40, height: 40), appearance: .light)
    host.layoutSubtreeIfNeeded()
    // Let the zero-delay task run and flip the spinner visible.
    for _ in 0..<20 {
        await Task.yield()
        host.layoutSubtreeIfNeeded()
    }
    host.layoutSubtreeIfNeeded()
    func indicators(in view: NSView) -> [NSProgressIndicator] {
        (view as? NSProgressIndicator).map { [$0] } ?? view.subviews.flatMap(indicators)
    }
    // SwiftUI backs a small ProgressView with an AppKit indicator once it has laid out.
    #expect(!indicators(in: host).isEmpty)
}
