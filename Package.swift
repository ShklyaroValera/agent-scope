// swift-tools-version: 6.0
import PackageDescription

// The app target is `AgentScopeApp`, not `AgentScope`: on case-insensitive APFS its binary would
// collide with the `agentscope` CLI in `.build/<config>/`. `scripts/build-app.sh` renames it inside the bundle.
var package = Package(
    name: "AgentScope",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AgentScopeKit", targets: ["AgentScopeKit"]),
        .executable(name: "agentscope", targets: ["agentscope"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
    ],
    targets: [
        .target(name: "AgentScopeKit"),
        .executableTarget(
            name: "agentscope",
            dependencies: [
                "AgentScopeKit",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/AgentScopeCLI",
            resources: [.embedInCode("Web/index.html")]
        ),
        .testTarget(name: "AgentScopeKitTests", dependencies: ["AgentScopeKit"]),
    ]
)

// The menu bar app is macOS only; on Windows `agentscope serve` shows the same data in the browser.
#if os(macOS)
package.products.append(.executable(name: "AgentScopeApp", targets: ["AgentScopeApp"]))
package.targets.append(.executableTarget(name: "AgentScopeApp", dependencies: ["AgentScopeKit"]))
#endif
