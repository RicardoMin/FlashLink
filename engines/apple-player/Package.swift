// swift-tools-version: 5.9
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import PackageDescription

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let repoRoot = packageDir.deletingLastPathComponent().deletingLastPathComponent()
let clientCoreSrcDir = repoRoot.appendingPathComponent("engines/client-core/src").path

func defaultPrebuiltLibDir() -> String {
    if let envDir = ProcessInfo.processInfo.environment["FLASHLINK_APPLE_CLIENT_CORE_LIB_DIR"],
       !envDir.isEmpty {
        return envDir
    }
    #if arch(arm64)
    let hostSlice = "macos-arm64"
    #else
    let hostSlice = "macos-x86_64"
    #endif
    return repoRoot
        .appendingPathComponent("target/apple-player/prebuilt")
        .appendingPathComponent(hostSlice)
        .path
}

let prebuiltLibDir = defaultPrebuiltLibDir()

let package = Package(
    name: "FlashLinkApplePlayer",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(
            name: "FlashLinkApplePlayer",
            targets: ["FlashLinkApplePlayer"]
        ),
        .executable(
            name: "FlashLinkApplePlayerDemo",
            targets: ["FlashLinkApplePlayerDemo"]
        ),
    ],
    targets: [
        .target(
            name: "CFlashLinkClientCore",
            path: "Sources/CFlashLinkClientCore",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-I", clientCoreSrcDir]),
            ],
            linkerSettings: [
                .unsafeFlags(["-L", prebuiltLibDir]),
                .linkedLibrary("flashlink-client-core-all"),
            ]
        ),
        .target(
            name: "FlashLinkApplePlayer",
            dependencies: ["CFlashLinkClientCore"],
            path: "Sources/FlashLinkApplePlayer"
        ),
        .executableTarget(
            name: "FlashLinkApplePlayerDemo",
            dependencies: ["FlashLinkApplePlayer"],
            path: "Sources/FlashLinkApplePlayerDemo"
        ),
        .testTarget(
            name: "FlashLinkApplePlayerTests",
            dependencies: ["FlashLinkApplePlayer", "CFlashLinkClientCore"],
            path: "Tests/FlashLinkApplePlayerTests"
        ),
    ]
)
