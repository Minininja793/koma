// swift-tools-version: 6.0

import Foundation
import PackageDescription

// CommandLineTools on Swift 6.4+ ships libTestingMacros.dylib under
// usr/lib/swift/host/plugins/testing, which SwiftPM's default build system
// omits from the macro plugin search path when full Xcode is not installed.
private let cltTestingPluginPath = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
private var testSwiftSettings: [SwiftSetting] {
    if FileManager.default.fileExists(atPath: cltTestingPluginPath) {
        return [.unsafeFlags(["-plugin-path", cltTestingPluginPath])]
    }
    return []
}

let package = Package(
    name: "Koma",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "KomaCore",
            targets: ["KomaCore"]
        ),
        .library(
            name: "KomaMetal",
            targets: ["KomaMetal"]
        ),
        .library(
            name: "KomaMCPLib",
            targets: ["KomaMCPLib"]
        ),
        .executable(
            name: "koma-cli",
            targets: ["KomaCLI"]
        ),
        .executable(
            name: "koma-mcp",
            targets: ["KomaMCP"]
        ),
        .executable(
            name: "Koma",
            targets: ["KomaApp"]
        ),
    ],
    targets: [
        .target(
            name: "KomaCore",
            path: "Sources/KomaCore"
        ),
        .target(
            name: "KomaMetal",
            dependencies: ["KomaCore"],
            path: "Sources/KomaMetal",
            resources: [
                .copy("Shaders"),
            ]
        ),
        .target(
            name: "KomaMCPLib",
            dependencies: ["KomaCore", "KomaMetal"],
            path: "Sources/KomaMCPLib"
        ),
        .executableTarget(
            name: "KomaCLI",
            dependencies: ["KomaCore", "KomaMetal"],
            path: "Sources/KomaCLI"
        ),
        .executableTarget(
            name: "KomaMCP",
            dependencies: ["KomaMCPLib", "KomaCore", "KomaMetal"],
            path: "Sources/KomaMCP"
        ),
        .target(
            name: "KomaStudio",
            dependencies: ["KomaCore", "KomaMetal"],
            path: "Sources/KomaApp"
        ),
        .executableTarget(
            name: "KomaApp",
            dependencies: ["KomaStudio"],
            path: "Sources/KomaLauncher"
        ),
        .testTarget(
            name: "KomaCoreTests",
            dependencies: ["KomaCore"],
            path: "Tests/KomaCoreTests",
            swiftSettings: testSwiftSettings
        ),
        .testTarget(
            name: "KomaMetalTests",
            dependencies: ["KomaCore", "KomaMetal"],
            path: "Tests/KomaMetalTests",
            swiftSettings: testSwiftSettings
        ),
        .testTarget(
            name: "KomaMCPTests",
            dependencies: ["KomaCore", "KomaMetal", "KomaMCPLib"],
            path: "Tests/KomaMCPTests",
            swiftSettings: testSwiftSettings
        ),
        .testTarget(
            name: "KomaAppTests",
            dependencies: ["KomaStudio", "KomaCore", "KomaMetal", "KomaMCPLib"],
            path: "Tests/KomaAppTests",
            swiftSettings: testSwiftSettings
        ),
    ]
)
