// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "TeleporterStudio",
    platforms: [
        .macOS(.v26),
    ],
    products: [
        .library(
            name: "TeleporterCore",
            targets: ["TeleporterCore"]
        ),
        .library(
            name: "TeleporterPresentation",
            targets: ["TeleporterPresentation"]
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
        .target(
            name: "TeleporterPresentation",
            dependencies: ["TeleporterCore"],
            path: "Sources/TeleporterPresentation"
        ),
        .executableTarget(
            name: "TeleporterStudio",
            dependencies: ["TeleporterCore", "TeleporterPresentation"],
            path: "Sources/TeleporterStudio"
        ),
        .testTarget(
            name: "TeleporterCoreTests",
            dependencies: ["TeleporterCore"],
            path: "Tests/TeleporterCoreTests"
        ),
        .testTarget(
            name: "TeleporterPresentationTests",
            dependencies: [
                "TeleporterPresentation",
                "TeleporterCore",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "Tests/TeleporterPresentationTests"
        ),
    ]
)
