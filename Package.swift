// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "MeatboxCore",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "MeatboxCore", targets: ["MeatboxCore"]),
        .library(name: "MeatboxMedia", targets: ["MeatboxMedia"]),
    ],
    dependencies: [
        .package(url: "https://github.com/anomalyco/tear", exact: "0.3.1"),
    ],
    targets: [
        .target(name: "MeatboxCore"),
        .target(name: "MeatboxMedia", dependencies: ["MeatboxCore"]),
        .testTarget(name: "MeatboxCoreTests", dependencies: [
            "MeatboxCore",
            .product(name: "TearPBT", package: "tear"),
        ]),
        .testTarget(name: "MeatboxMediaTests", dependencies: ["MeatboxMedia"]),
    ]
)
