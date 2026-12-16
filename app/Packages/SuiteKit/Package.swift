// swift-tools-version: 6.2
// SuiteKit — app-agnostic building blocks shared by every app in the suite.
// Rule: nothing in here may know about MongoDB or Bison.
import PackageDescription

let common: [SwiftSetting] = [
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("ExistentialAny"),
]
let ui: [SwiftSetting] = common + [.defaultIsolation(MainActor.self)]

let package = Package(
    name: "SuiteKit",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "SuiteCore", targets: ["SuiteCore"]),
        .library(name: "SuiteDesign", targets: ["SuiteDesign"]),
        .library(name: "SuiteUI", targets: ["SuiteUI"]),
        .library(name: "SuiteEditor", targets: ["SuiteEditor"]),
        .library(name: "SuiteStorage", targets: ["SuiteStorage"]),
        .library(name: "SuiteKeychain", targets: ["SuiteKeychain"]),
        .library(name: "SuiteSSH", targets: ["SuiteSSH"]),
        // The app's single OpenSSL. Every vendored C library that needs OpenSSL (libssh2 here,
        // libmongoc in MongoKit) is built against it and leaves its symbols undefined, so
        // exactly one copy is linked. Built by scripts/build-cmongo.sh. The product isn't called
        // COpenSSL like its module: Swift 6.4's build engine would write it over the xcframework's
        // own libCOpenSSL.a ("Multiple commands produce").
        .library(name: "OpenSSL", targets: ["COpenSSL"]),
        .library(name: "SuiteDiagnostics", targets: ["SuiteDiagnostics"]),
        .library(name: "SuiteSettings", targets: ["SuiteSettings"]),
        .library(name: "SuiteUpdates", targets: ["SuiteUpdates"]),
        .library(name: "MCPWire", targets: ["MCPWire"]),
        .library(name: "MCPCore", targets: ["MCPCore"]),
        .library(name: "MCPPolicy", targets: ["MCPPolicy"]),
        .library(name: "MCPAudit", targets: ["MCPAudit"]),
        .library(name: "MCPTransports", targets: ["MCPTransports"]),
        .library(name: "MCPAppKitUI", targets: ["MCPAppKitUI"]),
        .library(name: "MCPStdioRelay", targets: ["MCPStdioRelay"]),
        .library(name: "SuiteTestSupport", targets: ["SuiteTestSupport"]),
    ],
    dependencies: [
        .package(url: "https://github.com/pointfreeco/swift-snapshot-testing", from: "1.19.0"),
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.9.0"),
    ],
    targets: [
        // Core
        .target(name: "SuiteCore", swiftSettings: common),
        .target(name: "SuiteDesign", dependencies: ["SuiteCore"], swiftSettings: ui),
        .target(name: "SuiteUI", dependencies: ["SuiteDesign"], swiftSettings: ui),
        .target(name: "SuiteEditor", dependencies: ["SuiteDesign"], swiftSettings: ui),
        .target(
            name: "SuiteStorage",
            dependencies: ["SuiteCore", .product(name: "GRDB", package: "GRDB.swift")],
            swiftSettings: common
        ),
        .target(name: "SuiteKeychain", dependencies: ["SuiteCore"], swiftSettings: common),
        // Prebuilt static C libraries; Vendor/ is a symlink to app/Vendor.
        .binaryTarget(name: "COpenSSL", path: "Vendor/COpenSSL.xcframework"),
        .binaryTarget(name: "CSSH2", path: "Vendor/CSSH2.xcframework"),  // scripts/build-cssh2.sh
        .target(name: "SuiteSSH", dependencies: ["SuiteCore", "CSSH2", "COpenSSL"], swiftSettings: common),
        .target(name: "SuiteDiagnostics", dependencies: ["SuiteCore"], swiftSettings: common),
        .target(name: "SuiteSettings", dependencies: ["SuiteDesign"], swiftSettings: ui),
        .target(name: "SuiteUpdates", swiftSettings: common),
        // MCP framework (generic; app-specific tools live in each app's kit)
        .target(name: "MCPWire", swiftSettings: common),
        .target(name: "MCPCore", dependencies: ["MCPWire"], swiftSettings: common),
        .target(name: "MCPPolicy", dependencies: ["MCPCore", "MCPWire"], swiftSettings: common),
        .target(
            name: "MCPAudit",
            dependencies: [
                "MCPPolicy", "MCPCore", "MCPWire", "SuiteStorage", .product(name: "GRDB", package: "GRDB.swift"),
            ],
            swiftSettings: common
        ),
        .target(name: "MCPTransports", dependencies: ["MCPCore", "MCPWire"], swiftSettings: common),
        .target(
            name: "MCPAppKitUI", dependencies: ["MCPPolicy", "SuiteUI", "SuiteDesign"], swiftSettings: ui
        ),
        .target(name: "MCPStdioRelay", dependencies: ["MCPWire"], swiftSettings: common),
        // Test support (used by test targets across all packages)
        .target(
            name: "SuiteTestSupport",
            dependencies: [
                "SuiteCore",
                "SuiteKeychain",
                "SuiteUpdates",
                .product(name: "SnapshotTesting", package: "swift-snapshot-testing"),
            ],
            swiftSettings: common
        ),
        // Tests
        .testTarget(name: "SuiteCoreTests", dependencies: ["SuiteCore", "SuiteTestSupport"], swiftSettings: common),
        .testTarget(
            name: "SuiteDesignTests",
            dependencies: ["SuiteDesign", "SuiteTestSupport"],
            exclude: ["__Snapshots__"],
            swiftSettings: ui
        ),
        .testTarget(name: "SuiteTestSupportTests", dependencies: ["SuiteTestSupport"], swiftSettings: common),
        .testTarget(
            name: "SuiteStorageTests",
            dependencies: ["SuiteStorage", "SuiteTestSupport", .product(name: "GRDB", package: "GRDB.swift")],
            swiftSettings: common
        ),
        .testTarget(
            name: "SuiteKeychainTests",
            dependencies: ["SuiteKeychain", "SuiteTestSupport"],
            swiftSettings: common
        ),
        .testTarget(
            name: "SuiteUITests",
            dependencies: ["SuiteUI", "SuiteTestSupport"],
            exclude: ["__Snapshots__"],
            swiftSettings: ui
        ),
        .testTarget(
            name: "SuiteEditorTests",
            dependencies: ["SuiteEditor", "SuiteDesign", "SuiteTestSupport"],
            exclude: ["__Snapshots__"],
            swiftSettings: ui
        ),
        .testTarget(name: "SuiteSSHTests", dependencies: ["SuiteSSH", "SuiteTestSupport"], swiftSettings: common),
        .testTarget(
            name: "SuiteUpdatesTests",
            dependencies: ["SuiteUpdates", "SuiteTestSupport"],
            swiftSettings: common
        ),
        .testTarget(name: "MCPWireTests", dependencies: ["MCPWire", "SuiteTestSupport"], swiftSettings: common),
        .testTarget(
            name: "MCPCoreTests",
            dependencies: ["MCPCore", "MCPWire", "SuiteTestSupport"],
            swiftSettings: common
        ),
        .testTarget(
            name: "MCPPolicyTests",
            dependencies: ["MCPPolicy", "MCPCore", "MCPWire", "SuiteTestSupport"],
            swiftSettings: common
        ),
        .testTarget(
            name: "MCPAuditTests",
            dependencies: [
                "MCPAudit", "MCPPolicy", "MCPCore", "MCPWire", "SuiteStorage", "SuiteTestSupport",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            swiftSettings: common
        ),
        .testTarget(
            name: "MCPTransportsTests",
            dependencies: ["MCPTransports", "MCPCore", "MCPWire", "SuiteTestSupport"],
            swiftSettings: common
        ),
        .testTarget(
            name: "MCPAppKitUITests",
            dependencies: ["MCPAppKitUI", "MCPPolicy", "SuiteDesign", "SuiteTestSupport"],
            exclude: ["__Snapshots__"],
            swiftSettings: ui
        ),
        .testTarget(
            name: "MCPStdioRelayTests",
            dependencies: ["MCPStdioRelay", "MCPWire", "SuiteTestSupport"],
            swiftSettings: common
        ),
    ]
)
