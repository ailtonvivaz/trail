// swift-tools-version: 6.2

import PackageDescription

// The Swift side of Trail: what Trail Desktop and Trail Mobile are made of. The daemon (`traild`), the command
// line and the MCP server (`trail`) are the Rust workspace in `rust/`; the apps reach them through TrailClient.

let openAPIGenerator = Target.PluginUsage.plugin(name: "OpenAPIGenerator", package: "swift-openapi-generator")
let crypto = Target.Dependency.product(name: "Crypto", package: "swift-crypto")
let openAPIRuntime = Target.Dependency.product(name: "OpenAPIRuntime", package: "swift-openapi-runtime")

let package = Package(
    name: "Trail",
    platforms: [
        // Running minimum, not the building one: we build with Xcode 27 and the macOS 27 SDK, while Trail
        // runs on macOS 26.3 and up.
        .macOS("26.3"),
        // Trail Mobile (`Apps/TrailMobile`) uses TrailClient, TrailMedia, TrailMirror, TrailAppUI and TrailLogging.
        .iOS(.v26),
    ],
    products: [
        .library(name: "TrailLogging", targets: ["TrailLogging"]),
        .library(name: "TrailClient", targets: ["TrailClient"]),
        .library(name: "TrailMedia", targets: ["TrailMedia"]),
        .library(name: "TrailMirror", targets: ["TrailMirror"]),
        .library(name: "TrailAppUI", targets: ["TrailAppUI"]),
        // Everything Trail Desktop links, as the one TrailKit.framework of the app bundle, so the app and its
        // hosted tests run a single copy of this code.
        .library(
            name: "TrailKit",
            type: .dynamic,
            targets: [
                "TrailLogging", "TrailInstallation", "TrailGestureGeometry", "TrailVideoTiming",
                "TrailRemotePairing", "TrailAPITypes", "TrailCoreAPI", "TrailToolCalls", "TrailClient",
                "TrailAgentSetup", "TrailMedia", "TrailIcons", "TrailMirror", "TrailAppUI",
            ],
        ),
    ],
    dependencies: [
        .package(
            url: "https://github.com/swiftlang/swift-subprocess.git",
            exact: "0.4.0",
        ),
        .package(
            url: "https://github.com/apple/swift-openapi-generator.git",
            exact: "1.13.0",
        ),
        .package(
            url: "https://github.com/apple/swift-openapi-runtime.git",
            exact: "1.12.0",
        ),
        .package(
            url: "https://github.com/apple/swift-openapi-urlsession.git",
            exact: "1.3.1",
        ),
        .package(
            url: "https://github.com/apple/swift-http-types.git",
            exact: "1.6.0",
        ),
        .package(
            url: "https://github.com/apple/swift-log.git",
            exact: "1.14.0",
        ),
        .package(
            url: "https://github.com/apple/swift-crypto.git",
            exact: "4.5.1",
        ),
        .package(
            url: "https://github.com/apple/swift-certificates.git",
            exact: "1.19.4",
        ),
        .package(
            url: "https://github.com/apple/swift-asn1.git",
            exact: "1.7.1",
        ),
    ],
    targets: [
        // Trail's one logging front end, the sinks every process installs first thing, and the bridge
        // for third-party libraries that log through swift-log. Every target logs through it.
        .target(
            name: "TrailLogging",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                crypto,
            ],
            path: "Sources/Core/TrailLogging",
        ),
        .testTarget(
            name: "TrailLoggingTests",
            dependencies: ["TrailLogging"],
            path: "Tests/Core/TrailLoggingTests",
        ),
        // Which traild build a process is and where Trail keeps its data: one rule for the client and
        // the daemon.
        .target(name: "TrailInstallation", dependencies: ["TrailLogging"], path: "Sources/Core/TrailInstallation"),
        .testTarget(
            name: "TrailInstallationTests",
            dependencies: ["TrailInstallation"],
            path: "Tests/Core/TrailInstallationTests",
        ),
        // Pure gesture geometry shared by the runtime (CLI/MCP) and the clients' mirror (⌥ + 2…5), so a
        // multi-finger gesture lands the same from both; no dependencies.
        .target(name: "TrailGestureGeometry", path: "Sources/Core/TrailGestureGeometry"),
        // Pure video clocks and the still-stretch rule on the standard library alone: the recorder, the
        // exporter and the desktop's live preview decide and map time with the same code.
        .target(name: "TrailVideoTiming", path: "Sources/Core/TrailVideoTiming"),
        // The nearby-pairing confirmation code, pure swift-crypto: the one rule for the device (through
        // TrailClient) and the daemon.
        .target(
            name: "TrailRemotePairing",
            dependencies: [crypto],
            path: "Sources/Core/TrailRemotePairing",
        ),
        // The generated OpenAPI types, compiled once: TrailClient generates only its operations and imports
        // these.
        .target(
            name: "TrailAPITypes",
            dependencies: [
                "TrailCoreAPI",
                openAPIRuntime,
            ],
            path: "Sources/Core/TrailAPITypes",
            plugins: [
                openAPIGenerator,
            ],
        ),
        // Agent tool calls (`{"fill": {...}}`) read once for the batch and the scenario file, into the wire
        // requests of each tool's own call.
        .target(
            name: "TrailToolCalls",
            dependencies: ["TrailAPITypes"],
            path: "Sources/Core/TrailToolCalls",
        ),
        .testTarget(
            name: "TrailToolCallsTests",
            dependencies: ["TrailToolCalls", "TrailAPITypes"],
            path: "Tests/Core/TrailToolCallsTests",
        ),
        // The slice of the contract the remote client uses (23 operations + the WebSocket payload schemas):
        // types and client, compiled for iOS and macOS.
        .target(
            name: "TrailCoreAPI",
            dependencies: [
                openAPIRuntime,
            ],
            path: "Sources/Core/TrailCoreAPI",
            plugins: [
                openAPIGenerator,
            ],
        ),
        .target(
            name: "TrailClient",
            dependencies: [
                "TrailAPITypes",
                "TrailToolCalls",
                "TrailCoreAPI",
                "TrailLogging",
                "TrailInstallation",
                "TrailRemotePairing",
                crypto,
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "Logging", package: "swift-log"),
                openAPIRuntime,
                .product(name: "OpenAPIURLSession", package: "swift-openapi-urlsession"),
                // Starting `traild` is the host's job; on iPhone and iPad the client only reaches a
                // daemon that already runs on a Mac.
                .product(
                    name: "Subprocess",
                    package: "swift-subprocess",
                    condition: .when(platforms: [.macOS, .linux, .windows]),
                ),
            ],
            path: "Sources/Client/TrailClient",
            plugins: [
                openAPIGenerator,
            ],
        ),
        .testTarget(
            name: "TrailClientTests",
            dependencies: [
                "TrailClient",
                "TrailToolCalls",
                "TrailAPITypes",
                "TrailCoreAPI",
                crypto,
                .product(name: "SwiftASN1", package: "swift-asn1"),
                .product(name: "X509", package: "swift-certificates"),
            ],
            path: "Tests/Client/TrailClientTests",
        ),
        .executableTarget(name: "TrailSkillGenerator", path: "scripts/TrailSkillGenerator"),
        .plugin(name: "TrailSkillPlugin", capability: .buildTool(), dependencies: ["TrailSkillGenerator"]),
        // The skills and the MCP registration Trail Desktop installs in coding agents.
        .target(
            name: "TrailAgentSetup",
            dependencies: ["TrailLogging"],
            path: "Sources/Client/TrailAgentSetup",
            plugins: [.plugin(name: "TrailSkillPlugin")],
        ),
        .testTarget(
            name: "TrailAgentSetupTests",
            dependencies: ["TrailAgentSetup", "TrailInstallation", "TrailLogging"],
            path: "Tests/Client/TrailAgentSetupTests",
        ),
        // What a Capture looks like once it leaves: the device's 2D frame or its 3D model (RealityKit,
        // offscreen), the touches and the export. The daemon and the desktop draw with the same code.
        .target(
            name: "TrailMedia",
            dependencies: ["TrailLogging", "TrailVideoTiming"],
            path: "Sources/Media/TrailMedia",
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("ImageIO"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalPerformanceShaders"),
                .linkedFramework("RealityKit"),
            ],
        ),
        .testTarget(
            name: "TrailMediaTests",
            dependencies: ["TrailMedia", "TrailVideoTiming"],
            path: "Tests/Media/TrailMediaTests",
        ),
        // The build command declares both the symbol catalog and the matching Swift name table.
        .plugin(name: "TrailIconsPlugin", capability: .buildTool()),
        .target(
            name: "TrailIcons",
            path: "Sources/Client/TrailIcons",
            plugins: [.plugin(name: "TrailIconsPlugin")],
        ),
        // The device mirror both clients show: stream decoding, screen geometry and the held device.
        // Trail Desktop on the Mac and Trail Mobile on iPhone and iPad (`Apps/TrailMobile`) share it.
        .target(
            name: "TrailMirror",
            dependencies: ["TrailClient", "TrailMedia", "TrailLogging", "TrailGestureGeometry", "TrailIcons"],
            // The marks of the agents (`DeviceSymbol`).
            path: "Sources/Client/TrailMirror",
            resources: [.process("Resources")],
            linkerSettings: [
                // The video view: its sample buffer display layer and the Core Image filters the
                // Mac draws over it.
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("VideoToolbox"),
            ],
        ),
        .testTarget(
            name: "TrailMirrorTests",
            dependencies: ["TrailMirror", "TrailClient", "TrailMedia"],
            path: "Tests/Client/TrailMirrorTests",
        ),
        // The client UI both apps share: the device canvas first (`Device/`), the state its
        // controllers keep (`State/`) and the few platform adapters (`Platform/`, the only place that
        // may ask which OS it runs on). Its text keys live in each app's catalog.
        .target(
            name: "TrailAppUI",
            dependencies: ["TrailMirror", "TrailClient", "TrailMedia", "TrailLogging", "TrailToolCalls"],
            path: "Sources/Client/TrailAppUI",
        ),
        .testTarget(
            name: "TrailAppUITests",
            dependencies: ["TrailAppUI", "TrailMirror", "TrailClient", "TrailMedia", "TrailToolCalls"],
            path: "Tests/Client/TrailAppUITests",
        ),
    ],
    swiftLanguageModes: [.v6],
)
