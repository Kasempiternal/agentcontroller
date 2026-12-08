// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "AgentController",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AgentController", targets: ["App"]),
        // NOT "agentcontroller": SwiftPM writes every product into the same build
        // directory, and macOS ships a case-INSENSITIVE filesystem, so a product
        // differing from "AgentController" only in case is literally the same file:
        // whichever links last silently overwrites the other. build.sh installs this
        // product under the name users type.
        .executable(name: "agentcontroller-cli", targets: ["CLI"]),
    ],
    targets: [
        // Leaf value & shared primitives module: zero internal dependencies so
        // AccessibilityEngine, ScreenCapture, and CLICore never depend on MCPServer.
        .target(
            name: "CoreJSON",
            path: "Sources/CoreJSON"
        ),
        .target(
            name: "PortOwnership",
            path: "Sources/PortOwnership"
        ),
        .target(
            name: "CLICore",
            dependencies: ["CoreJSON", "PortOwnership"],
            path: "Sources/CLICore"
        ),
        .executableTarget(
            name: "CLI",
            dependencies: ["CoreJSON", "CLICore"],
            path: "Sources/CLI"
        ),
        .target(
            name: "MCPServer",
            dependencies: ["CoreJSON"],
            path: "Sources/MCPServer"
        ),
        .target(
            name: "AccessibilityEngine",
            dependencies: ["CoreJSON"],
            path: "Sources/AccessibilityEngine"
        ),
        .target(
            name: "ScreenCapture",
            dependencies: ["CoreJSON"],
            path: "Sources/ScreenCapture"
        ),
        .target(
            name: "MCPTools",
            dependencies: ["CoreJSON", "AccessibilityEngine", "ScreenCapture", "MCPServer", "PortOwnership"],
            path: "Sources/MCPTools"
        ),
        // Testable menu-bar app logic and SwiftUI views, separated from the @main entry point.
        .target(
            name: "AppCore",
            dependencies: ["CoreJSON", "MCPServer", "AccessibilityEngine", "ScreenCapture", "MCPTools"],
            path: "Sources/AppCore"
        ),
        .executableTarget(
            name: "App",
            dependencies: ["AppCore"],
            path: "Sources/App",
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", "Resources/Info.plist"]),
            ]
        ),
        .testTarget(
            name: "AgentControllerTests",
            dependencies: ["CoreJSON", "MCPServer", "AccessibilityEngine", "MCPTools", "ScreenCapture", "CLICore", "PortOwnership", "AppCore"],
            path: "Tests/AgentControllerTests"
        ),
    ]
)
