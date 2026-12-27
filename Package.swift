// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "OpenReFrame",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "OpenReFrame", targets: ["OpenReFrame"]),
        .executable(name: "reframe", targets: ["reframe"])
    ],
    targets: [
        .target(name: "OpenReFrame"),
        .executableTarget(name: "reframe", dependencies: ["OpenReFrame"]),
        .testTarget(name: "OpenReFrameTests", dependencies: ["OpenReFrame"])
    ]
)
