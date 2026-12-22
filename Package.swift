// swift-tools-version: 5.10
import PackageDescription

#if os(Linux)
// Linux UI is ui/linux-qt (C++ Qt 6); the SwiftUI window is macOS only.
let uiProducts: [Product] = []
let uiTargets: [Target] = []
#else
let uiProducts: [Product] = [
    // AppAtticUI, not AppAttic: APFS is case-insensitive, so AppAttic and appattic are the same file.
    .executable(name: "AppAtticUI", targets: ["AppAttic"]),
]
let uiTargets: [Target] = [
    .executableTarget(
        name: "AppAttic",
        dependencies: ["AppAtticScan"]
    ),
]
#endif

let package = Package(
    name: "AppAttic",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(name: "AppAtticScan", targets: ["AppAtticScan"]),
        .executable(name: "appattic", targets: ["AppAtticCLI"]),
    ] + uiProducts,
    targets: [
        .target(
            name: "AppAtticScan",
            resources: [.copy("linux-system-names.txt")]
        ),
        .executableTarget(name: "AppAtticCLI", dependencies: ["AppAtticScan"]),
        .executableTarget(
            name: "appattic-bench",
            dependencies: ["AppAtticScan"],
            path: "benchmarks/AppAtticBench"
        ),
        .testTarget(
            name: "AppAtticScanTests",
            dependencies: ["AppAtticScan"],
            path: "tests/AppAtticScanTests"
        ),
    ] + uiTargets
)
