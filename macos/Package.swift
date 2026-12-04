// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "TeleporterStudio",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "TeleporterCore",
            targets: ["TeleporterCore"]
        ),
        .executable(
            name: "TeleporterStudio",
            targets: ["TeleporterStudio"]
        ),
    ],
    targets: [
        .target(
            name: "TeleporterCore",
            path: "Sources/TeleporterCore"
        ),
        .executableTarget(
            name: "TeleporterStudio",
            dependencies: ["TeleporterCore"],
            path: "Sources/TeleporterStudio"
        ),
        .testTarget(
            name: "TeleporterCoreTests",
            dependencies: ["TeleporterCore"],
            path: "Tests/TeleporterCoreTests"
        ),
    ]
)
