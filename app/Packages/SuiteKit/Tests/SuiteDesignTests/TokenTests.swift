import AppKit
import SuiteDesign
import Testing

@Test("data font size is clamped to its range")
func dataFontClamping() {
    #expect(DataFontSize(3).points == DataFontSize.range.lowerBound)
    #expect(DataFontSize(99).points == DataFontSize.range.upperBound)
    #expect(DataFontSize.default.points == 12)
}

@Test("zooming steps by one point and stops at the bounds")
func dataFontZoom() {
    #expect(DataFontSize.default.zoomedIn().points == 13)
    #expect(DataFontSize.default.zoomedOut().points == 11)
    let max = DataFontSize(DataFontSize.range.upperBound)
    #expect(!max.canZoomIn)
    #expect(max.zoomedIn() == max)
    let min = DataFontSize(DataFontSize.range.lowerBound)
    #expect(!min.canZoomOut)
    #expect(min.zoomedOut() == min)
    #expect(DataFontSize.default.canZoomIn && DataFontSize.default.canZoomOut)
}

@Test("data fonts are monospaced at the requested size")
func dataFonts() {
    let font = Typography.dataNSFont(DataFontSize(14))
    #expect(font.pointSize == 14)
    #expect(font.isFixedPitch)
    _ = Typography.data(DataFontSize(14), weight: .semibold)
}

@Test("spacing follows the 4-pt grid")
func spacingScale() {
    let scale = [Spacing.xs, Spacing.s, Spacing.m, Spacing.l, Spacing.xl, Spacing.xxl, Spacing.windowMargin]
    #expect(scale.allSatisfy { $0.truncatingRemainder(dividingBy: 4) == 0 })
    #expect(Spacing.xxs == 2)
}

@Test("environment labels and tints exist for every real environment")
func environments() {
    #expect(DeploymentEnvironment.none.label == nil)
    #expect(DeploymentEnvironment.none.tint == nil)
    for env in DeploymentEnvironment.allCases where env != .none {
        #expect(env.label?.isEmpty == false)
        #expect(env.tint != nil)
    }
}

@Test("automatic chrome resolves to glass on macOS 26+ and material before")
func chromeResolution() {
    if #available(macOS 26, *) {
        #expect(ChromeStyle.automatic.resolvesToGlass)
    } else {
        #expect(!ChromeStyle.automatic.resolvesToGlass)
    }
    #expect(ChromeStyle.glass.resolvesToGlass)
    #expect(!ChromeStyle.material.resolvesToGlass)
}
