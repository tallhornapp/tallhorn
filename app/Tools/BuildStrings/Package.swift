// swift-tools-version: 6.0
import PackageDescription

// Generates the app's String Catalog from Localizations/*.json and checks the code against it.
// Run from `app/`: `swift run --package-path Tools/BuildStrings build-strings [check]`.
let package = Package(
    name: "BuildStrings",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "build-strings", targets: ["BuildStrings"])],
    targets: [
        .target(name: "StringsCore"),
        .executableTarget(name: "BuildStrings", dependencies: ["StringsCore"]),
        .testTarget(name: "StringsCoreTests", dependencies: ["StringsCore"]),
    ],
    swiftLanguageModes: [.v6]
)
