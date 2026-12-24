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
            path: "Sources/AgentScopeCLI"
        ),
        .testTarget(name: "AgentScopeKitTests", dependencies: ["AgentScopeKit"]),
    ]
)

// The menu bar app is macOS only; on Windows `agentscope serve` shows the same data in the browser.
#if os(macOS)
package.products.append(.executable(name: "AgentScopeApp", targets: ["AgentScopeApp"]))
package.targets.append(.executableTarget(name: "AgentScopeApp", dependencies: ["AgentScopeKit"]))
#elseif os(Windows)
package.targets.first { $0.name == "agentscope" }?.dependencies.append("AgentScopeServer")
package.targets.append(.target(name: "AgentScopeServer", dependencies: ["AgentScopeKit"], resources: [.embedInCode("Web/index.html")]))

// The tray app needs Microsoft's WebView2 SDK, which `scripts/build-windows-app.ps1` downloads.
if let sdk = Context.environment["WEBVIEW2_SDK"], let resources = Context.environment["AGENTSCOPE_RESOURCES"] {
    package.targets += [
        .target(
            name: "CWindowsUI",
            cxxSettings: [.unsafeFlags(["-I\(sdk)/build/native/include"])],
            linkerSettings: [
                .unsafeFlags(["-L\(sdk)/build/native/x64"]),
                .linkedLibrary("WebView2LoaderStatic"), .linkedLibrary("user32"), .linkedLibrary("gdi32"), .linkedLibrary("gdiplus"),
                .linkedLibrary("shell32"), .linkedLibrary("shlwapi"), .linkedLibrary("ole32"), .linkedLibrary("dwmapi"),
                .linkedLibrary("advapi32"), .linkedLibrary("version"),
            ]
        ),
        .executableTarget(
            name: "AgentScopeWindows",
            dependencies: ["AgentScopeKit", "AgentScopeServer", "CWindowsUI"],
            linkerSettings: [.unsafeFlags(["-Xlinker", "/SUBSYSTEM:WINDOWS", "-Xlinker", "/ENTRY:mainCRTStartup", "-Xlinker", resources])]
        ),
    ]
}
#endif
