import BisonDomain
import CoreGraphics
import Foundation
import Testing

@testable import BisonUI

@Test("the pointer picks every point at the nearest x, so each series shows in the popover", .spec("DSH-03"))
func nearestXPicksEverySeries() {
    // Two series at x 10 and 50, one point at 90; a point with no position (off the scale) is never picked.
    let positions: [CGFloat?] = [10, 50, 10, 50, 90, nil]
    #expect(DashboardChart.nearest(positions, to: 12) == [0, 2])
    #expect(DashboardChart.nearest(positions, to: 31) == [1, 3])  // nearer 50 than 10
    #expect(DashboardChart.nearest(positions, to: 400) == [4])
    #expect(DashboardChart.nearest([nil], to: 0).isEmpty)
    #expect(DashboardChart.nearest([], to: 0).isEmpty)
}

@Test("on a scatter or heatmap the pointer picks the one point nearest it", .spec("DSH-03"))
func nearestPointInTwoDimensions() {
    let xs: [CGFloat?] = [10, 10, 80, nil]
    let ys: [CGFloat?] = [10, 70, 40, 0]
    #expect(DashboardChart.nearest(xs: xs, ys: ys, to: CGPoint(x: 12, y: 60)) == 1)
    #expect(DashboardChart.nearest(xs: xs, ys: ys, to: CGPoint(x: 70, y: 40)) == 2)
    #expect(DashboardChart.nearest(xs: [], ys: [], to: .zero) == nil)
}

@Test("a donut's slice under the pointer is found clockwise from the top, never in the hole", .spec("DSH-03"))
func donutSliceUnderPointer() {
    let center = CGPoint(x: 100, y: 100)
    // Quarters: 0 top-right, 1 bottom-right, 2 bottom-left, 3 top-left (screen y grows downward).
    let values = [1.0, 1, 1, 1]
    func slice(_ x: CGFloat, _ y: CGFloat) -> Int? {
        DashboardChart.sector(at: CGPoint(x: x, y: y), center: center, radius: 100, innerRatio: 0.5, values: values)
    }
    #expect(slice(140, 30) == 0)
    #expect(slice(170, 160) == 1)
    #expect(slice(30, 160) == 2)
    #expect(slice(30, 40) == 3)
    #expect(slice(110, 100) == nil)  // in the hole
    #expect(slice(100, -10) == nil)  // outside the ring
    // A slice's share follows its value, negative values take none: 3 of 4 is the first 270°, the rest the last.
    let uneven = [3.0, -2, 1]
    #expect(
        DashboardChart.sector(at: CGPoint(x: 30, y: 160), center: center, radius: 100, innerRatio: 0.5, values: uneven)
            == 0)
    #expect(
        DashboardChart.sector(at: CGPoint(x: 30, y: 40), center: center, radius: 100, innerRatio: 0.5, values: uneven)
            == 2)
    #expect(
        DashboardChart.sector(at: CGPoint(x: 140, y: 30), center: center, radius: 100, innerRatio: 0.5, values: [0])
            == nil)
}

@Test("a short unit without letters is set as part of the number, a word after it", .spec("DSH-03"))
func metricUnits() {
    #expect(WidgetContentView.unitIsSymbol("%"))
    #expect(
        WidgetContentView.unitIsSymbol("‰") && WidgetContentView.unitIsSymbol("°")
            && WidgetContentView.unitIsSymbol("$"))
    #expect(!WidgetContentView.unitIsSymbol("orders"))
    #expect(!WidgetContentView.unitIsSymbol("ms"))
    #expect(!WidgetContentView.unitIsSymbol("%%%"))
}
