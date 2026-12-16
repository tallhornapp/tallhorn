import SnapshotTesting
import SuiteDesign
import SuiteTestSupport
import SwiftUI
import Testing

@MainActor
private func floatingBarDemo(_ style: ChromeStyle) -> some View {
    ZStack {
        Color(nsColor: .textBackgroundColor)
        FloatingBar(style: style) {
            Button("Load More") {}
            Button("Run", systemImage: "play.fill") {}.prominentActionStyle(style)
        }
    }
}

@MainActor
@Test(
    "material fallback (macOS 15 look) matches the reference", .tags(.snapshot), arguments: SnapshotAppearance.allCases)
func floatingBarMaterial(appearance: SnapshotAppearance) {
    assertHostedSnapshot(
        of: floatingBarDemo(.material), size: CGSize(width: 320, height: 90), appearance: appearance,
        as: .image(perceptualPrecision: 0.98), named: appearance.rawValue)
}

/// Glass is composited by the window server and can't be snapshotted offscreen; this only proves
/// the glass branch builds and lays out. Visual checks happen in manual QA.
@MainActor
@Test("glass variant lays out at its intrinsic size")
func floatingBarGlassLayout() {
    let host = snapshotHost(floatingBarDemo(.glass), size: CGSize(width: 320, height: 90), appearance: .dark)
    #expect(host.fittingSize.width > 0)
}

@MainActor
@Test(.tags(.snapshot), arguments: SnapshotAppearance.allCases)
func environmentBadges(appearance: SnapshotAppearance) {
    let view = HStack(spacing: Spacing.s) {
        ForEach(DeploymentEnvironment.allCases, id: \.self) { EnvironmentBadge($0) }
    }
    .padding()
    .background(Color(nsColor: .windowBackgroundColor))
    assertHostedSnapshot(
        of: view, size: CGSize(width: 360, height: 44), appearance: appearance, as: .image(perceptualPrecision: 0.98),
        named: appearance.rawValue)
}

@MainActor
@Test("a compact environment badge shows the environment's letter, the same in every language")
func compactEnvironmentBadge() {
    #expect(DeploymentEnvironment.allCases.map(\.initial) == [nil, "D", "S", "P"])
    let full = NSHostingView(rootView: EnvironmentBadge(.development)).fittingSize
    let compact = NSHostingView(rootView: EnvironmentBadge(.development, compact: true)).fittingSize
    // Narrower, and the same height, so a row doesn't jump between the two.
    #expect(compact.width < full.width / 3 && compact.height == full.height)
}
