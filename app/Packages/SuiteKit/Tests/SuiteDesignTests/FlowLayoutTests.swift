import SuiteDesign
import SuiteTestSupport
import SwiftUI
import Testing

@Test("a flow fills lines left to right and wraps what doesn't fit")
func flowWraps() {
    let sizes = [CGSize(width: 40, height: 20), CGSize(width: 60, height: 20), CGSize(width: 50, height: 20)]
    let frames = FlowLayout.frames(for: sizes, width: 110, spacing: 6, lineSpacing: 4)
    #expect(frames[0] == CGRect(x: 0, y: 0, width: 40, height: 20))
    #expect(frames[1] == CGRect(x: 46, y: 0, width: 60, height: 20))  // 40 + 6 + 60 = 106 fits in 110
    #expect(frames[2] == CGRect(x: 0, y: 24, width: 50, height: 20))  // the next line
}

@Test("a line is as tall as its tallest item, which smaller items centre on")
func flowLineHeights() {
    let sizes = [CGSize(width: 20, height: 10), CGSize(width: 20, height: 30), CGSize(width: 20, height: 10)]
    let frames = FlowLayout.frames(for: sizes, width: 50, spacing: 5, lineSpacing: 2)
    #expect(frames[0].minY == 10 && frames[1].minY == 0)  // centred on the 30-pt line
    #expect(frames[2] == CGRect(x: 0, y: 32, width: 20, height: 10))
}

@Test("an item wider than the line gets a line of its own, narrowed to fit")
func flowNarrowsWideItems() {
    let sizes = [CGSize(width: 30, height: 20), CGSize(width: 500, height: 20), CGSize(width: 30, height: 20)]
    let frames = FlowLayout.frames(for: sizes, width: 100, spacing: 6, lineSpacing: 4)
    #expect(frames[1] == CGRect(x: 0, y: 24, width: 100, height: 20))
    #expect(frames[2].minY == 48)
    #expect(FlowLayout.frames(for: [], width: 100, spacing: 6, lineSpacing: 4).isEmpty)
}

@MainActor
@Test("chips in a flow lay out in a hosted view, on and off")
func chipsInAFlow() {
    let view = FlowLayout {
        Toggle("one", isOn: .constant(true)).toggleStyle(.chip)
        Toggle("two", isOn: .constant(false)).toggleStyle(.chip)
        Toggle("three", isOn: .constant(true)).toggleStyle(.chip).disabled(true)
    }
    let host = snapshotHost(view, size: CGSize(width: 120, height: 80), appearance: .light)
    #expect(host.fittingSize.height > 0)
}
