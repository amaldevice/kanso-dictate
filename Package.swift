// swift-tools-version: 6.0
import Foundation
import PackageDescription

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path

let package = Package(
    name: "KansoDictate",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "KansoCore", targets: ["KansoCore"]),
        .executable(name: "KansoDictate", targets: ["KansoDictate"]),
        .executable(name: "KansoCoreTests", targets: ["KansoCoreTests"])
    ],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", from: "1.1.1")
    ],
    targets: [
        // CCactus wraps the prebuilt Cactus static library (pinned by
        // scripts/fetch-cactus.sh). An XCFramework binaryTarget was tried
        // first but SwiftPM's explicit-module scanner fails to resolve its
        // headers on the current toolchain (all modulemap/umbrella variants),
        // so the library is linked directly. unsafeFlags therefore only
        // supports local/path consumers — this package is a terminal app.
        .target(
            name: "CCactus",
            linkerSettings: [
                .linkedLibrary("cactus"),
                .linkedLibrary("c++"),
                .unsafeFlags(["-L\(packageDir)/Sources/CCactus/lib"])
            ]
        ),
        // Header only. The library (35 MB) is fetched and bundled by
        // scripts/build-app.sh and opened with dlopen, so a clean checkout
        // builds and tests without it.
        .target(name: "CSherpaOnnx"),
        .target(
            name: "KansoCore",
            dependencies: [
                .product(name: "WhisperKit", package: "argmax-oss-swift"),
                "CCactus",
                "CSherpaOnnx"
            ],
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        .executableTarget(
            name: "KansoDictate",
            dependencies: ["KansoCore"],
            exclude: ["Resources"],
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        // Compares local Indonesian models on your own recordings; see
        // Benchmarks/README.md. Never part of the app.
        .executableTarget(
            name: "KansoBenchmark",
            dependencies: ["KansoCore", "CSherpaOnnx"],
            path: "Benchmarks/KansoBenchmark",
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        .executableTarget(
            name: "KansoCoreTests",
            dependencies: ["KansoCore"],
            path: "Tests/KansoCoreTests",
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        )
    ]
)
