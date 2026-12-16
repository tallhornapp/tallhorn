// swift-tools-version: 6.0
// Spike S1: prove Vendor/CMongo.xcframework (built by scripts/build-cmongo.sh) links and
// works from Swift 6 against a real mongod. Not part of the app; see docs/spikes/S1-cmongo.md.
import PackageDescription

let package = Package(
    name: "s1-cmongo",
    platforms: [.macOS(.v15)],
    targets: [
        .binaryTarget(name: "CMongo", path: "../../Vendor/CMongo.xcframework"),
        .executableTarget(
            name: "s1-smoke",
            dependencies: ["CMongo"],
            swiftSettings: [.enableUpcomingFeature("NonisolatedNonsendingByDefault")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
