// swift-tools-version: 6.2
// MongoKit — the MongoDB driver layer: CMongo (libmongoc/libbson binary), BSONCore (pure Swift),
// MongoCore (the only module allowed to touch C). See docs/ARCHITECTURE.md §4.
import PackageDescription

let common: [SwiftSetting] = [
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("ExistentialAny"),
]

let package = Package(
    name: "MongoKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "BSONCore", targets: ["BSONCore"]),
        .library(name: "MongoCore", targets: ["MongoCore"]),
        .library(name: "MongoTestSupport", targets: ["MongoTestSupport"]),
    ],
    dependencies: [
        .package(path: "../SuiteKit")
    ],
    targets: [
        .target(name: "BSONCore", swiftSettings: common),
        // Built by scripts/build-cmongo.sh (spike S1, docs/spikes/S1-cmongo.md); Vendor/ is a symlink to app/Vendor.
        // libCMongo.a leaves OpenSSL undefined: it links against SuiteKit's COpenSSL, the app's only OpenSSL
        // (shared with libssh2 in SuiteSSH).
        .binaryTarget(name: "CMongo", path: "Vendor/CMongo.xcframework"),
        .target(
            name: "MongoCore",
            dependencies: [
                "BSONCore", "CMongo",
                .product(name: "OpenSSL", package: "SuiteKit"),
                .product(name: "SuiteCore", package: "SuiteKit"),
            ],
            swiftSettings: common
        ),
        .target(name: "MongoTestSupport", swiftSettings: common),
        .testTarget(
            name: "BSONCoreTests",
            dependencies: ["BSONCore", .product(name: "SuiteTestSupport", package: "SuiteKit")],
            resources: [.copy("Resources/bson-corpus")],
            swiftSettings: common
        ),
        .testTarget(
            name: "MongoCoreTests",
            dependencies: [
                "MongoCore", "MongoTestSupport", .product(name: "SuiteTestSupport", package: "SuiteKit"),
            ],
            swiftSettings: common
        ),
        .testTarget(
            name: "MongoTestSupportTests",
            dependencies: ["MongoTestSupport", .product(name: "SuiteTestSupport", package: "SuiteKit")],
            swiftSettings: common
        ),
    ]
)
