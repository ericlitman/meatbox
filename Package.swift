// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "MeatboxCore",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "MeatboxCore", targets: ["MeatboxCore"]),
    ],
    targets: [
        .target(name: "MeatboxCore"),
        .testTarget(name: "MeatboxCoreTests", dependencies: ["MeatboxCore"]),
    ]
)
