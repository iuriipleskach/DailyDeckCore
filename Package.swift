// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "DailyDeckCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
        .watchOS(.v10)
    ],
    products: [
        .library(
            name: "DailyDeckCore",
            targets: ["DailyDeckCore"]
        )
    ],
    targets: [
        .target(
            name: "DailyDeckCore"
        ),
        .testTarget(
            name: "DailyDeckCoreTests",
            dependencies: ["DailyDeckCore"]
        )
    ],
    swiftLanguageModes: [.v6]
)
