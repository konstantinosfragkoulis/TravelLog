// swift-tools-version: 6.2
//
// LegacyStoreKit reads the released app's SwiftData store (schemas V3 through
// V21) for the one-time migration into the own-SQLite store. It is the only
// code in the app that links SwiftData, Core Data or CloudKit mirroring, and
// it ships in the migration release only.

import PackageDescription

let package = Package(
    name: "LegacyStoreKit",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        // Dynamic, so hosted test bundles that `@testable import TravelLog`
        // resolve the app's single copy instead of linking a second one.
        .library(name: "LegacyStoreKit", type: .dynamic, targets: ["LegacyStoreKit"]),
    ],
    targets: [
        .target(
            name: "LegacyStoreKit",
            swiftSettings: [.enableUpcomingFeature("InternalImportsByDefault")]
        ),
        .testTarget(
            name: "LegacyStoreKitTests",
            dependencies: ["LegacyStoreKit"],
            resources: [.copy("Resources")],
            swiftSettings: [.enableUpcomingFeature("InternalImportsByDefault")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
