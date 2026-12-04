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
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.1"),
    ],
    targets: [
        .target(
            name: "TeleporterCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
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
