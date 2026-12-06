// swift-tools-version: 5.10
// SPDX-License-Identifier: GPL-3.0-only
import PackageDescription

let package = Package(
    name: "AgentShelf",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AgentShelfCore", targets: ["AgentShelfCore"]),
        .library(name: "AgentShelfGitHub", targets: ["AgentShelfGitHub"]),
        .library(name: "AgentShelfWebsite", targets: ["AgentShelfWebsite"]),
        .library(name: "AgentShelfMedia", targets: ["AgentShelfMedia"]),
        .executable(name: "AgentShelfApp", targets: ["AgentShelfApp"]),
        .executable(name: "agentshelf", targets: ["AgentShelfCLI"])
    ],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "AgentShelfCore", dependencies: ["CSQLite"]),
        .target(name: "AgentShelfWebsite", dependencies: ["AgentShelfCore"], resources: [.process("Resources")]),
        .target(name: "AgentShelfMedia", dependencies: ["AgentShelfCore"]),
        .target(name: "AgentShelfGitHub", dependencies: ["AgentShelfCore", "AgentShelfWebsite"]),
        .executableTarget(name: "AgentShelfApp", dependencies: ["AgentShelfCore", "AgentShelfGitHub", "AgentShelfWebsite", "AgentShelfMedia"], resources: [.process("Resources")], linkerSettings: [.linkedFramework("AVKit")]),
        .executableTarget(name: "AgentShelfCLI", dependencies: ["AgentShelfCore", "AgentShelfGitHub", "AgentShelfWebsite", "AgentShelfMedia"]),
        .testTarget(name: "AgentShelfCoreTests", dependencies: ["AgentShelfCore"]),
        .testTarget(name: "AgentShelfCLITests", dependencies: ["AgentShelfCLI", "AgentShelfMedia"]),
        .testTarget(name: "AgentShelfMediaTests", dependencies: ["AgentShelfMedia"]),
        .testTarget(name: "AgentShelfGitHubTests", dependencies: ["AgentShelfGitHub"]),
        .testTarget(name: "AgentShelfAppTests", dependencies: ["AgentShelfApp"]),
        .testTarget(name: "AgentShelfWebsiteTests", dependencies: ["AgentShelfWebsite"])
    ]
)
