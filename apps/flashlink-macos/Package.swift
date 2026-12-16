// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FlashLinkMac",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "FlashLinkMacCore", targets: ["FlashLinkMacCore"]),
        .executable(name: "FlashLinkMacApp", targets: ["FlashLinkMacApp"]),
    ],
    targets: [
        .target(name: "FlashLinkMacCore"),
        .executableTarget(name: "FlashLinkMacApp", dependencies: ["FlashLinkMacCore"]),
        .executableTarget(name: "FlashLinkMacCoreTests", dependencies: ["FlashLinkMacCore"], path: "Tests/FlashLinkMacCoreTests"),
    ]
)
