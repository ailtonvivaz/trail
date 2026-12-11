// swift-tools-version: 6.2

import Foundation
import PackageDescription

var products: [Product] = [
    .library(name: "TrailRuntime", targets: ["TrailRuntime"]),
    .library(name: "TrailLogging", targets: ["TrailLogging"]),
    .library(name: "TrailAndroidEmulator", targets: ["TrailAndroidEmulator"]),
    .library(name: "TrailAndroidEmulatorTools", targets: ["TrailAndroidEmulatorTools"]),
    .library(name: "TrailAndroidEmulatorControl", targets: ["TrailAndroidEmulatorControl"]),
    .library(name: "TrailTools", targets: ["TrailTools"]),
    .library(name: "TrailClient", targets: ["TrailClient"]),
    .library(name: "TrailMCP", targets: ["TrailMCP"]),
    .executable(name: "trail-input-benchmark", targets: ["TrailInputBenchmarks"]),
    .executable(name: "trail-mcp-benchmark", targets: ["TrailMCPBenchmarks"]),
]

var packageDependencies: [Package.Dependency] = [
    .package(
        url: "https://github.com/apple/swift-collections.git",
        exact: "1.6.0",
    ),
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
        url: "https://github.com/apple/swift-argument-parser.git",
        exact: "1.8.1",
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
        url: "https://github.com/modelcontextprotocol/swift-sdk.git",
        exact: "0.12.1",
    ),
    .package(
        url: "https://github.com/swift-server/swift-service-lifecycle.git",
        exact: "2.11.0",
    ),
    .package(
        url: "https://github.com/apple/swift-nio.git",
        exact: "2.101.3",
    ),
    .package(
        url: "https://github.com/tayloraswift/swift-png.git",
        exact: "4.5.1",
    ),
    // JPEG encoding of a reduced screenshot off the Mac (the Mac uses ImageIO): pure Swift, no system library.
    // The pairing QR code off the Mac (the Mac uses CoreImage): Nayuki's encoder in pure Swift, MIT.
    .package(
        url: "https://github.com/fwcd/swift-qrcode-generator.git",
        exact: "2.0.2",
    ),
    .package(
        url: "https://github.com/tayloraswift/swift-jpeg.git",
        exact: "2.1.0",
    ),
    .package(
        url: "https://github.com/apple/swift-nio-ssl.git",
        exact: "2.37.2",
    ),
    .package(
        url: "https://github.com/apple/swift-certificates.git",
        exact: "1.19.4",
    ),
    .package(
        url: "https://github.com/apple/swift-asn1.git",
        exact: "1.7.1",
    ),
    // Android Emulator gRPC (camera scene without reboot). Generated sources are checked in;
    // see scripts/generate-android-emulator-grpc.sh.
    .package(
        url: "https://github.com/grpc/grpc-swift-2.git",
        exact: "2.4.4",
    ),
    .package(
        url: "https://github.com/grpc/grpc-swift-nio-transport.git",
        // 2.11 needs swift-nio 2.104; the package pins swift-nio 2.101.3.
        exact: "2.10.0",
    ),
    .package(
        url: "https://github.com/grpc/grpc-swift-protobuf.git",
        exact: "2.5.0",
    ),
    .package(
        url: "https://github.com/apple/swift-protobuf.git",
        exact: "1.39.0",
    ),
    // Scenario files (`.trailscn`): YAML read as nodes with line:column. Already in the
    // graph through swift-openapi-generator; TrailWorkspace is its only runtime user.
    .package(
        url: "https://github.com/jpsim/Yams",
        exact: "6.2.2",
    ),
]

// The Rust staticlib of the physical iPhone transport, built by
// scripts/build-trail-idevice.sh. Its targets exist only once the library does, so a checkout without
// Rust still builds everything else; CI and the Desktop build run the script first.
let trailIDeviceLibraryDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
    + "/native/TrailIDevice/out"
let trailIDeviceIsBuilt = FileManager.default.fileExists(
    atPath: trailIDeviceLibraryDirectory + "/libtrail_idevice.a"
)

var daemonDependencies: [Target.Dependency] = [
    "TrailLogging",
    "TrailAndroidDevice",
    "TrailAndroidEmulator",
    "TrailInstallation",
    "TrailAndroidDeviceTools",
    "TrailAndroidEmulatorTools",
    "TrailAndroidShared",
    "TrailAndroidToolsShared",
    "TrailRuntime",
    "TrailScreenRecording",
    "TrailCaptureFrame",
    "TrailTools",
    "TrailRemotePairing",
    "TrailWorkspace",
    .product(name: "Crypto", package: "swift-crypto"),
    .product(name: "Logging", package: "swift-log"),
    .product(name: "HTTPTypes", package: "swift-http-types"),
    .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
    .product(name: "NIOCore", package: "swift-nio"),
    .product(name: "NIOHTTP1", package: "swift-nio"),
    .product(name: "NIOPosix", package: "swift-nio"),
    .product(name: "NIOSSL", package: "swift-nio-ssl"),
    // TLSUserEvent: the proxy tells an abandoned TLS handshake from an idle tunnel.
    .product(name: "NIOTLS", package: "swift-nio"),
    .product(name: "SwiftASN1", package: "swift-asn1"),
    .product(name: "X509", package: "swift-certificates"),
]

#if !os(Windows)
    packageDependencies.append(contentsOf: [
        .package(
            url: "https://github.com/hummingbird-project/hummingbird.git",
            exact: "2.25.0",
        ),
        .package(
            url: "https://github.com/hummingbird-project/hummingbird-websocket.git",
            exact: "2.7.0",
        ),
        .package(
            url: "https://github.com/hummingbird-project/swift-openapi-hummingbird.git",
            exact: "2.0.1",
        ),
    ])
    daemonDependencies.append(contentsOf: [
        .product(name: "Hummingbird", package: "hummingbird"),
        .product(name: "HummingbirdTLS", package: "hummingbird"),
        .product(name: "HummingbirdWebSocket", package: "hummingbird-websocket"),
        .product(name: "OpenAPIHummingbird", package: "swift-openapi-hummingbird"),
        .product(name: "UnixSignals", package: "swift-service-lifecycle"),
    ])
#endif

#if os(macOS)
    daemonDependencies.append(contentsOf: [
        "TrailIOSSimulator", "TrailIOSSimulatorTools", "TrailMedia", "TrailIOSDevice", "TrailIOSDeviceTools",
        "TrailLocationMapKit",
    ])
    if trailIDeviceIsBuilt {
        daemonDependencies.append("TrailIOSDeviceIDevice")
    }
#endif

var androidDeviceDependencies: [Target.Dependency] = [
    "TrailAndroidADB",
    "TrailAndroidShared",
    "TrailRuntime",
    // The mirror (scrcpy server jar, pinned by SHA-256) and its socket reads.
    .product(name: "Crypto", package: "swift-crypto"),
    .product(name: "NIOCore", package: "swift-nio"),
    .product(name: "NIOPosix", package: "swift-nio"),
    .product(name: "PNG", package: "swift-png"),
    .product(name: "Subprocess", package: "swift-subprocess"),
]
// Screen video records the device's encoded stream into MP4 segments on every host.
androidDeviceDependencies.append("TrailScreenRecording")
#if os(macOS)
    // TrailMedia is declared on macOS only, so the dependency is too: a platform condition still
    // needs the target to exist.
    androidDeviceDependencies.append("TrailMedia")
#endif

var androidSharedDependencies: [Target.Dependency] = [
    "TrailRuntime",
    .product(name: "Crypto", package: "swift-crypto"),
    .product(name: "NIOCore", package: "swift-nio"),
    .product(name: "NIOPosix", package: "swift-nio"),
    .product(name: "Subprocess", package: "swift-subprocess"),
    // Raw deflate of an APK's manifest off the Mac (the Mac uses Compression).
    .product(name: "LZ77", package: "swift-png", condition: .when(platforms: [.linux])),
]
// The screen video both Android adapters record from the shared stream hub, on every host.
androidSharedDependencies.append("TrailScreenRecording")

var androidEmulatorDependencies: [Target.Dependency] = [
    "TrailAndroidEmulatorControl",
    "TrailAndroidShared",
    "TrailInstallation",
    "TrailRuntime",
    .product(name: "Crypto", package: "swift-crypto"),
    .product(name: "PNG", package: "swift-png"),
    .product(name: "Subprocess", package: "swift-subprocess"),
]
var androidEmulatorTestDependencies: [Target.Dependency] = [
    "TrailAndroidEmulator",
    "TrailAndroidEmulatorControl",
    "TrailAndroidShared",
    "TrailRuntime",
    "TrailRuntimeTestSupport",
]
androidEmulatorDependencies.append("TrailScreenRecording")
#if os(macOS) || os(Linux)
    // The Emulator mirror encodes H.264 on the host: VideoToolbox on the Mac, libavcodec loaded at
    // run time on Linux. Windows builds the Android adapter without a mirror.
    androidEmulatorDependencies.append("TrailH264Encoding")
    androidEmulatorTestDependencies.append("TrailH264Encoding")
#endif

// The MP4 writer under screen video: AVAssetWriter on the Mac, libavformat (loaded at run time,
// CTrailFFmpeg) on Linux; other hosts build it without a writer.
var screenRecordingDependencies: [Target.Dependency] = ["TrailLogging", "TrailRuntime", "TrailCaptureFrame"]
#if os(Linux)
    screenRecordingDependencies.append("CTrailFFmpeg")
#endif

var targets: [Target] = [
    // Trail's one logging front end, the sinks every process installs first thing, and the bridge
    // for third-party libraries that log through swift-log. Every target logs through it.
    .target(
        name: "TrailLogging",
        dependencies: [
            .product(name: "Logging", package: "swift-log"),
            .product(name: "Crypto", package: "swift-crypto"),
        ],
        path: "Sources/Core/TrailLogging",
    ),
    .testTarget(
        name: "TrailLoggingTests",
        dependencies: ["TrailLogging"],
        path: "Tests/Core/TrailLoggingTests",
    ),
    // Portable facts about the host every layer may state (how Trail names the computer, URLSession
    // timeouts it honors): Foundation only, so the runtime may import it.
    .target(name: "TrailHost", path: "Sources/Core/TrailHost"),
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
    .target(
        name: "TrailRuntime",
        dependencies: [
            "TrailLogging",
            "TrailHost",
            "TrailGestureGeometry",
            .product(name: "Crypto", package: "swift-crypto"),
            .product(name: "DequeModule", package: "swift-collections"),
        ],
        path: "Sources/Core/TrailRuntime",
    ),
    // What every Android adapter shares: host tooling and adb commands, the Runner
    // (artifact, install, process, transport, private protocol), applications, logs, TalkBack and
    // the screen stream hub. Emulator- and device-specific parts stay in their own targets.
    .target(
        name: "TrailAndroidShared",
        dependencies: androidSharedDependencies,
        path: "Sources/Platforms/Android/TrailAndroidShared",
    ),
    .testTarget(
        name: "TrailAndroidSharedTests",
        dependencies: [
            "TrailAndroidShared", "TrailRuntime", "TrailRuntimeTestSupport",
            .product(name: "LZ77", package: "swift-png", condition: .when(platforms: [.linux])),
        ],
        path: "Tests/Platforms/Android/TrailAndroidSharedTests",
    ),
    .target(
        name: "TrailAndroidEmulator",
        dependencies: androidEmulatorDependencies,
        path: "Sources/Platforms/Android/TrailAndroidEmulator",
    ),
    .testTarget(
        name: "TrailAndroidEmulatorTests",
        dependencies: androidEmulatorTestDependencies,
        path: "Tests/Platforms/Android/TrailAndroidEmulatorTests",
    ),
    // The adb server's smart-socket protocol (track-devices, host:transport, shell) without
    // spawning `adb`. Shared by every Android adapter; physical devices use it first.
    .target(
        name: "TrailAndroidADB",
        dependencies: [
            "TrailLogging",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
        ],
        path: "Sources/Platforms/Android/TrailAndroidADB",
    ),
    .testTarget(
        name: "TrailAndroidADBTests",
        dependencies: [
            "TrailAndroidADB",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
        ],
        path: "Tests/Platforms/Android/TrailAndroidADBTests",
    ),
    // Physical Android devices: one device per `ro.serialno`, USB and Wi‑Fi routes.
    .target(
        name: "TrailAndroidDevice",
        dependencies: androidDeviceDependencies,
        path: "Sources/Platforms/Android/TrailAndroidDevice",
    ),
    // Tools of physical Android devices: the shared adb + Runner Tools over the
    // Session's own adb route.
    .target(
        name: "TrailAndroidDeviceTools",
        dependencies: [
            "TrailAndroidDevice",
            "TrailAndroidShared",
            "TrailAndroidToolsShared",
            "TrailRuntime",
            "TrailTools",
        ],
        path: "Sources/Platforms/Android/TrailAndroidDeviceTools",
    ),
    .testTarget(
        name: "TrailAndroidDeviceToolsTests",
        dependencies: [
            "TrailAndroidDeviceTools",
            "TrailAndroidDevice",
            "TrailAndroidShared",
            "TrailAndroidToolsShared",
            "TrailRuntime",
            "TrailRuntimeTestSupport",
            "TrailTools",
        ],
        path: "Tests/Platforms/Android/TrailAndroidDeviceToolsTests",
    ),
    .testTarget(
        name: "TrailAndroidDeviceTests",
        dependencies: [
            "TrailAndroidDevice",
            "TrailAndroidADB",
            "TrailAndroidShared",
            "TrailRuntime",
            "TrailRuntimeTestSupport",
            .product(name: "Crypto", package: "swift-crypto"),
        ],
        path: "Tests/Platforms/Android/TrailAndroidDeviceTests",
    ),
    .target(
        name: "TrailAndroidEmulatorControl",
        dependencies: [
            "TrailRuntime",
            .product(name: "GRPCCore", package: "grpc-swift-2"),
            .product(name: "GRPCNIOTransportHTTP2", package: "grpc-swift-nio-transport"),
            .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
            .product(name: "SwiftProtobuf", package: "swift-protobuf"),
        ],
        path: "Sources/Platforms/Android/TrailAndroidEmulatorControl",
        exclude: ["Proto"],
    ),
    .testTarget(
        name: "TrailAndroidEmulatorControlTests",
        dependencies: ["TrailAndroidEmulatorControl", "TrailRuntime"],
        path: "Tests/Platforms/Android/TrailAndroidEmulatorControlTests",
    ),
    // Android Tools shared by the Emulator and physical devices: adb + Runner tools
    // (logs, performance, accessibility, clipboard, permissions, app data, regional, screen
    // reader, React Native, crashes) implemented once over `AndroidToolsBacking`.
    // SQLite off Apple platforms (App Data tables), loaded at run time like FFmpeg: the Linux build
    // needs no -dev package, and a host without libsqlite3.so.0 runs with App Data tables unavailable.
    .target(
        name: "CTrailSQLite",
        path: "Sources/Core/CTrailSQLite",
        linkerSettings: [
            .linkedLibrary("dl", .when(platforms: [.linux])),
            .linkedLibrary("pthread", .when(platforms: [.linux])),
        ],
    ),
    .target(
        name: "TrailAndroidToolsShared",
        dependencies: [
            "TrailAndroidShared",
            "TrailLogging",
            "TrailRuntime",
            "TrailTools",
            .target(name: "CTrailSQLite", condition: .when(platforms: [.linux])),
        ],
        path: "Sources/Platforms/Android/TrailAndroidToolsShared",
        // Apple's SQLite3 module; off Apple platforms `CTrailSQLite` loads the system library.
        linkerSettings: [.linkedLibrary("sqlite3", .when(platforms: [.macOS]))],
    ),
    .target(
        name: "TrailAndroidEmulatorTools",
        dependencies: [
            "TrailAndroidEmulator",
            "TrailAndroidEmulatorControl",
            "TrailAndroidShared",
            "TrailAndroidToolsShared",
            "TrailInstallation",
            "TrailRuntime",
            "TrailTools",
            .product(name: "Logging", package: "swift-log"),
            .product(name: "PNG", package: "swift-png"),
            .product(name: "Subprocess", package: "swift-subprocess"),
        ],
        path: "Sources/Platforms/Android/TrailAndroidEmulatorTools",
    ),
    .testTarget(
        name: "TrailAndroidEmulatorToolsTests",
        dependencies: [
            .target(name: "CTrailSQLite", condition: .when(platforms: [.linux])),
            "TrailAndroidEmulatorTools",
            "TrailAndroidEmulator",
            "TrailAndroidShared",
            "TrailAndroidToolsShared",
            "TrailTools",
            "TrailRuntime",
            "TrailRuntimeTestSupport",
        ],
        path: "Tests/Platforms/Android/TrailAndroidEmulatorToolsTests",
    ),
    // The WebSocket client for hosts whose Foundation has no working URLSessionWebSocketTask (Linux):
    // the daemon's channels (TrailClient) and React Native's debugger (TrailTools) share it.
    .target(
        name: "TrailWebSocket",
        dependencies: [
            "TrailLogging",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOHTTP1", package: "swift-nio"),
            .product(name: "NIOWebSocket", package: "swift-nio"),
        ],
        path: "Sources/Core/TrailWebSocket",
    ),
    .target(
        name: "TrailTools",
        dependencies: [
            "TrailRuntime",
            // React Native's debugger socket off Apple platforms (`CDPTransport+NIO`).
            .target(name: "TrailWebSocket", condition: .when(platforms: [.linux])),
        ],
        path: "Sources/Core/TrailTools",
    ),
    .testTarget(
        name: "TrailToolsTests",
        dependencies: ["TrailTools", "TrailRuntime", "TrailRuntimeTestSupport"],
        path: "Tests/Core/TrailToolsTests",
    ),
    // Project, Recording, Scenario and Run. Today: Scenario files and their Run.
    // Only the daemon links it; surfaces reach it through TrailClient.
    .target(
        name: "TrailWorkspace",
        dependencies: [
            "TrailLogging",
            "TrailRuntime",
            .product(name: "Crypto", package: "swift-crypto"),
            .product(name: "Yams", package: "Yams"),
        ],
        path: "Sources/Core/TrailWorkspace",
    ),
    .testTarget(
        name: "TrailWorkspaceTests",
        dependencies: ["TrailWorkspace", "TrailRuntime", "TrailRuntimeTestSupport"],
        path: "Tests/Core/TrailWorkspaceTests",
        resources: [.copy("Fixtures")],
    ),
    .testTarget(
        name: "TrailRuntimeTests",
        dependencies: ["TrailRuntime", "TrailRuntimeTestSupport", "TrailGestureGeometry"],
        path: "Tests/Core/TrailRuntimeTests",
    ),
    .target(
        name: "TrailRuntimeTestSupport",
        dependencies: ["TrailRuntime"],
        path: "Tests/Support/TrailRuntimeTestSupport",
    ),
    .executableTarget(
        name: "TrailRuntimeBenchmarks",
        dependencies: ["TrailRuntime", "TrailRuntimeTestSupport", "TrailGestureGeometry"],
        path: "scripts/benchmarks/TrailRuntimeBenchmarks",
    ),
    .executableTarget(
        name: "TrailInputBenchmarks",
        dependencies: ["TrailClient"],
        path: "scripts/benchmarks/TrailInputBenchmarks",
    ),
    // The nearby-pairing confirmation code, pure swift-crypto: the one rule for the device (through
    // TrailClient) and the daemon.
    .target(
        name: "TrailRemotePairing",
        dependencies: [.product(name: "Crypto", package: "swift-crypto")],
        path: "Sources/Core/TrailRemotePairing",
    ),
    // The generated OpenAPI types, compiled once and shared by the client (TrailClient) and the
    // server (TrailDaemon); both generate only their side and import these.
    .target(
        name: "TrailAPITypes",
        dependencies: [
            "TrailCoreAPI",
            .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
        ],
        path: "Sources/Core/TrailAPITypes",
        plugins: [
            .plugin(name: "OpenAPIGenerator", package: "swift-openapi-generator"),
        ],
    ),
    // The slice of the contract the Remote client uses (23 operations + the WebSocket payload schemas):
    // types and client, compiled for iOS and macOS. Nothing depends on it yet.
    .target(
        name: "TrailCoreAPI",
        dependencies: [
            .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
        ],
        path: "Sources/Core/TrailCoreAPI",
        plugins: [
            .plugin(name: "OpenAPIGenerator", package: "swift-openapi-generator"),
        ],
    ),
    .target(
        name: "TrailClient",
        dependencies: [
            "TrailHost",
            "TrailAPITypes",
            "TrailCoreAPI",
            "TrailLogging",
            "TrailInstallation",
            "TrailRemotePairing",
            .product(name: "Crypto", package: "swift-crypto"),
            .product(name: "HTTPTypes", package: "swift-http-types"),
            .product(name: "Logging", package: "swift-log"),
            .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
            .product(name: "OpenAPIURLSession", package: "swift-openapi-urlsession"),
            // Starting `traild` is the host's job; on iPhone and iPad the client only reaches a
            // daemon that already runs on a Mac.
            .product(
                name: "Subprocess",
                package: "swift-subprocess",
                condition: .when(platforms: [.macOS, .linux, .windows]),
            ),
            // Screenshot reduction off the Mac (`PortableScreenImageCodec`); the Mac uses ImageIO.
            .product(name: "PNG", package: "swift-png", condition: .when(platforms: [.linux])),
            .product(name: "JPEG", package: "swift-jpeg", condition: .when(platforms: [.linux])),
            // The pairing QR code off the Mac (`PhysicalDevicePairingQRCode+Portable`); the Mac uses CoreImage.
            .product(name: "QRCodeGenerator", package: "swift-qrcode-generator", condition: .when(platforms: [.linux])),
            // gzip and deflate network bodies off Apple platforms (`NetworkBodyDecoder`); Apple uses Compression.
            .product(name: "LZ77", package: "swift-png", condition: .when(platforms: [.linux])),
            // Daemon WebSockets off Apple platforms (`DaemonWebSocket`): distribution libcurl has no
            // WebSocket support, so URLSessionWebSocketTask never connects on Linux.
            .target(name: "TrailWebSocket", condition: .when(platforms: [.linux])),
        ],
        path: "Sources/Client/TrailClient",
        plugins: [
            .plugin(name: "OpenAPIGenerator", package: "swift-openapi-generator"),
        ],
    ),
    .testTarget(
        name: "TrailClientTests",
        dependencies: [
            "TrailClient",
            "TrailAPITypes",
            "TrailCoreAPI",
            .product(name: "Crypto", package: "swift-crypto"),
            .product(name: "SwiftASN1", package: "swift-asn1"),
            .product(name: "X509", package: "swift-certificates"),
        ],
        path: "Tests/Client/TrailClientTests",
    ),
    .target(
        name: "TrailMCP",
        dependencies: [
            "TrailLogging",
            "TrailClient",
            "TrailHost",
            "TrailInstallation",
            .product(name: "MCP", package: "swift-sdk"),
            .product(name: "Logging", package: "swift-log"),
            .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
        ],
        path: "Sources/Client/TrailMCP",
    ),
    .testTarget(
        name: "TrailMCPTests",
        dependencies: [
            "TrailMCP",
            "TrailClient",
            "TrailInstallation",
            .product(name: "MCP", package: "swift-sdk"),
            .product(name: "Crypto", package: "swift-crypto"),
        ],
        path: "Tests/Client/TrailMCPTests",
    ),
    .executableTarget(
        name: "TrailMCPBenchmarks",
        dependencies: ["TrailMCP"],
        path: "scripts/benchmarks/TrailMCPBenchmarks",
    ),
    // Xcode applies the OpenAPI build tool plugin on this library dependency of traild.
    .target(
        name: "TrailDaemon",
        dependencies: ["TrailAPITypes"] + daemonDependencies,
        path: "Sources/Server/TrailDaemon",
        plugins: [
            .plugin(name: "OpenAPIGenerator", package: "swift-openapi-generator"),
        ],
    ),
    .testTarget(
        name: "TrailDaemonTests",
        dependencies: [
            "TrailDaemon",
            "TrailClient",
            "TrailAPITypes",
            .product(name: "Hummingbird", package: "hummingbird"),
            "TrailRuntime",
            "TrailRuntimeTestSupport",
            .product(name: "HTTPTypes", package: "swift-http-types"),
            .product(name: "Logging", package: "swift-log"),
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOHTTP1", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOSSL", package: "swift-nio-ssl"),
            .product(name: "NIOTLS", package: "swift-nio"),
            .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
            .product(name: "Crypto", package: "swift-crypto"),
            .product(name: "X509", package: "swift-certificates"),
        ],
        path: "Tests/Server/TrailDaemonTests",
    ),
    .testTarget(
        name: "TrailWireContractTests",
        dependencies: ["TrailDaemon", "TrailClient", "TrailAPITypes", "TrailRuntime", "TrailRuntimeTestSupport"],
        path: "Tests/Server/TrailWireContractTests",
    ),
    .target(
        name: "TrailCommandLine",
        dependencies: [
            "TrailInstallation",
            "TrailLogging",
            "TrailClient",
            "TrailMCP",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
            .product(name: "Logging", package: "swift-log"),
        ],
        path: "Sources/Client/TrailCommandLine",
    ),
    .testTarget(
        name: "TrailCLITests",
        dependencies: [
            "TrailCommandLine", "TrailClient", "TrailInstallation", "TrailMCP",
            .product(name: "Crypto", package: "swift-crypto"),
            // PNG fixtures where CoreGraphics is missing.
            .product(name: "PNG", package: "swift-png", condition: .when(platforms: [.linux])),
        ],
        path: "Tests/Client/TrailCLITests",
    ),
]

// The daemon's recorder of a device's live encoded screen stream into MP4 segments. Kept out of
// TrailMedia so the iOS app (Trail Remote), which links TrailMedia, does not link TrailRuntime.
// A framed Capture's model every host shares (style, shell, geometry) and, on Linux, its cairo drawing
// (CTrailCairo, libcairo.so.2 loaded at run time); the Mac draws it with CoreImage in TrailMedia.
var captureFrameDependencies: [Target.Dependency] = ["TrailLogging"]
#if os(Linux)
    captureFrameDependencies.append("CTrailCairo")
    targets.append(
        .target(
            name: "CTrailCairo",
            path: "Sources/Media/CTrailCairo",
            linkerSettings: [.linkedLibrary("dl")],
        ),
    )
#endif
targets.append(
    .target(
        name: "TrailCaptureFrame",
        dependencies: captureFrameDependencies,
        path: "Sources/Media/TrailCaptureFrame",
    ),
)
targets.append(
    .target(
        name: "TrailScreenRecording",
        dependencies: screenRecordingDependencies,
        path: "Sources/Media/TrailScreenRecording",
        linkerSettings: [
            .linkedFramework("AVFoundation", .when(platforms: [.macOS])),
            .linkedFramework("CoreGraphics", .when(platforms: [.macOS])),
            .linkedFramework("CoreMedia", .when(platforms: [.macOS])),
        ],
    ),
)

#if os(macOS)
    products.append(.library(name: "TrailIOSSimulator", targets: ["TrailIOSSimulator"]))
    products.append(.library(name: "TrailIOSSimulatorTools", targets: ["TrailIOSSimulatorTools"]))
    products.append(.library(name: "TrailIOSShared", targets: ["TrailIOSShared"]))
    products.append(.library(name: "TrailMedia", targets: ["TrailMedia"]))
    products.append(.library(name: "TrailLocationMapKit", targets: ["TrailLocationMapKit"]))
    // MapKit place search, reverse lookup and road routing behind `LocationGeoService`. macOS only; the
    // daemon creates it, so the iOS app and the CLI never link MapKit for this.
    targets.append(
        .target(
            name: "TrailLocationMapKit",
            dependencies: ["TrailTools", "TrailLogging"],
            path: "Sources/Server/TrailLocationMapKit",
            linkerSettings: [
                .linkedFramework("CoreLocation"),
                .linkedFramework("MapKit"),
            ],
        ),
    )
    // What a Capture looks like once it leaves: the device's 2D frame or its 3D model (RealityKit,
    // offscreen), the touches and the export. The daemon and the desktop draw with the same code.
    targets.append(
        .target(
            name: "TrailMedia",
            dependencies: ["TrailLogging", "TrailCaptureFrame"],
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
    )
    products.append(.library(name: "TrailMirror", targets: ["TrailMirror"]))
    // The device mirror both clients show: stream decoding, screen geometry and the held device.
    // Trail Desktop on the Mac and Trail Remote on iPhone and iPad (`Apps/TrailRemote`) share it.
    targets.append(
        .target(
            name: "TrailMirror",
            dependencies: ["TrailClient", "TrailMedia", "TrailLogging", "TrailGestureGeometry"],
            // The iPhone Duo symbols for a system older than SF Symbols 2026.2 (`DeviceSymbol`).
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
    )
    targets.append(
        .testTarget(
            name: "TrailMirrorTests",
            dependencies: ["TrailMirror", "TrailClient", "TrailMedia"],
            path: "Tests/Client/TrailMirrorTests",
        ),
    )
    products.append(.library(name: "TrailAppUI", targets: ["TrailAppUI"]))
    // The client UI both apps share: the device canvas first (`Device/`), the state its
    // controllers keep (`State/`) and the few platform adapters (`Platform/`, the only place that
    // may ask which OS it runs on). Its text keys live in each app's catalog.
    targets.append(
        .target(
            name: "TrailAppUI",
            dependencies: ["TrailMirror", "TrailClient", "TrailMedia", "TrailLogging"],
            path: "Sources/Client/TrailAppUI",
        ),
    )
    targets.append(
        .testTarget(
            name: "TrailAppUITests",
            dependencies: ["TrailAppUI", "TrailMirror", "TrailClient", "TrailMedia"],
            path: "Tests/Client/TrailAppUITests",
        ),
    )
    targets.append(
        .testTarget(
            name: "TrailMediaTests",
            dependencies: ["TrailMedia", "TrailCaptureFrame"],
            path: "Tests/Media/TrailMediaTests",
        ),
    )
    // Hardware H.264 (VideoToolbox) for every screen stream encoded on the Mac: the iOS Simulator
    // framebuffer and the Android Emulator's gRPC frames.
    targets.append(
        .target(
            name: "TrailH264Encoding",
            dependencies: ["TrailRuntime"],
            path: "Sources/Media/TrailH264Encoding",
            linkerSettings: [
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("VideoToolbox"),
            ],
        ),
    )
    targets.append(
        .testTarget(
            name: "TrailH264EncodingTests",
            dependencies: ["TrailH264Encoding", "TrailScreenRecording", "TrailRuntime"],
            path: "Tests/Media/TrailH264EncodingTests",
        ),
    )
    // The DeviceKit chrome renderer both iOS adapters draw their device frame with: a transient, local
    // rendering of the Xcode installation's artwork. What names a device's type (simctl for the
    // Simulator, the model identifier for a physical iPhone) is injected.
    targets.append(
        .target(
            name: "TrailIOSDeviceFrame",
            dependencies: ["TrailLogging", "TrailRuntime"],
            path: "Sources/Platforms/iOS/TrailIOSDeviceFrame",
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
            ],
        ),
    )
    targets.append(
        .testTarget(
            name: "TrailIOSDeviceFrameTests",
            dependencies: ["TrailIOSDeviceFrame", "TrailRuntime", "TrailRuntimeTestSupport"],
            path: "Tests/Platforms/iOS/TrailIOSDeviceFrameTests",
        ),
    )
    // What the iOS Simulator and the physical iPhone share of accessibility: the role mapping, semantic
    // flags, fill rules and targeting rules. Pure over TrailRuntime and TrailTools (X-0).
    targets.append(
        .target(
            name: "TrailIOSAccessibility",
            dependencies: ["TrailRuntime", "TrailTools"],
            path: "Sources/Platforms/iOS/TrailIOSAccessibility",
        ),
    )
    targets.append(
        .testTarget(
            name: "TrailIOSAccessibilityTests",
            dependencies: ["TrailIOSAccessibility", "TrailRuntime", "TrailTools"],
            path: "Tests/Platforms/iOS/TrailIOSAccessibilityTests",
        ),
    )
    targets.append(
        .target(
            name: "TrailIOSSimulator",
            dependencies: [
                "TrailH264Encoding",
                "TrailInstallation",
                "TrailIOSAccessibility",
                "TrailIOSDeviceFrame",
                "TrailIOSShared",
                "TrailRuntime",
                "TrailScreenRecording",
                .product(name: "Subprocess", package: "swift-subprocess"),
            ],
            // `.copy`, not `.process`: a processed `.m` goes to the C compiler (see TrailIOSSimulatorTools).
            path: "Sources/Platforms/iOS/TrailIOSSimulator",
            resources: [
                .copy("SimulatorProfile/catalog-v1.json"),
                .copy("Resources/trail-sim-screen-reader.m"),
                .copy("Resources/trail-sim-regional-support.m"),
            ],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("ImageIO"),
                .linkedFramework("IOSurface"),
                .linkedFramework("VideoToolbox"),
            ],
        ),
    )
    targets.append(
        .testTarget(
            name: "TrailIOSSimulatorTests",
            dependencies: [
                "TrailH264Encoding",
                "TrailIOSAccessibility",
                "TrailIOSDeviceFrame",
                "TrailIOSShared",
                "TrailIOSSimulator",
                "TrailRuntime",
                "TrailRuntimeTestSupport",
            ],
            path: "Tests/Platforms/iOS/TrailIOSSimulatorTests",
        ),
    )
    // What the iOS Simulator and the physical iPhone read the same way: the `.ips` crash report and the
    // `log show --style ndjson` record. Pure Foundation over TrailTools models (TS-1).
    targets.append(
        .target(
            name: "TrailIOSShared",
            dependencies: ["TrailLogging", "TrailTools", "TrailRuntime"],
            path: "Sources/Platforms/iOS/TrailIOSShared",
        ),
    )
    targets.append(
        .testTarget(
            name: "TrailIOSSharedTests",
            dependencies: ["TrailIOSShared", "TrailTools", "TrailRuntime"],
            path: "Tests/Platforms/iOS/TrailIOSSharedTests",
        ),
    )
    targets.append(
        .target(
            name: "TrailIOSSimulatorTools",
            dependencies: [
                "TrailIOSAccessibility",
                "TrailIOSShared",
                "TrailTools",
                "TrailRuntime",
                "TrailIOSSimulator",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Subprocess", package: "swift-subprocess"),
                .product(name: "Logging", package: "swift-log"),
            ],
            // `.copy`, not `.process`: the SwiftPM 6.4 build system hands a processed `.m` to the
            // C compiler instead of bundling it, leaving the helper source out of the bundle.
            path: "Sources/Platforms/iOS/TrailIOSSimulatorTools",
            resources: [
                .copy("Resources/trail-sim-accessibility-settings.m"),
                .copy("Resources/trail-sim-notification-settings.m"),
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("ImageIO"),
            ],
        ),
    )
    targets.append(
        .testTarget(
            name: "TrailIOSSimulatorToolsTests",
            dependencies: [
                "TrailIOSShared",
                "TrailIOSSimulatorTools",
                "TrailTools",
                "TrailRuntime",
                "TrailRuntimeTestSupport",
            ],
            path: "Tests/Platforms/iOS/TrailIOSSimulatorToolsTests",
        ),
    )
#endif
#if os(Linux)
    // FFmpeg for the Linux H.264 encoder, loaded with dlopen (like Firefox): FFmpeg 6.1.1's public
    // headers are vendored (LGPL 2.1), so building needs no -dev package and the daemon starts
    // without FFmpeg; only the mirror needs libavcodec.so.60 at run time.
    targets.append(
        .target(
            name: "CTrailFFmpeg",
            path: "Sources/Media/CTrailFFmpeg",
            exclude: ["COPYING.LGPLv2.1", "README.md"],
            linkerSettings: [.linkedLibrary("dl")],
        ),
    )
    targets.append(
        .target(
            name: "TrailH264Encoding",
            dependencies: ["CTrailFFmpeg", "TrailLogging", "TrailRuntime"],
            path: "Sources/Media/TrailH264Encoding",
        ),
    )
    targets.append(
        .testTarget(
            name: "TrailH264EncodingTests",
            dependencies: ["TrailH264Encoding", "TrailScreenRecording", "TrailRuntime"],
            path: "Tests/Media/TrailH264EncodingTests",
        ),
    )
#endif

#if os(macOS)
    // Physical iPhone: usbmuxd presence, lockdown values and the descriptor (I1-b). Pure Swift above the
    // transport; the FFI-backed reader lives in TrailIOSDeviceIDevice, next to the Rust library.
    products.append(.library(name: "TrailIOSDevice", targets: ["TrailIOSDevice"]))
    targets.append(
        .target(
            name: "TrailIOSDevice",
            dependencies: ["TrailIOSAccessibility", "TrailIOSDeviceFrame", "TrailIOSShared", "TrailLogging", "TrailMedia", "TrailScreenRecording", "TrailRuntime"],
            path: "Sources/Platforms/iOS/TrailIOSDevice",
        ),
    )
    targets.append(
        .testTarget(
            name: "TrailIOSDeviceTests",
            dependencies: ["TrailIOSAccessibility", "TrailIOSDevice", "TrailIOSDeviceFrame", "TrailIOSShared", "TrailRuntime", "TrailRuntimeTestSupport"],
            path: "Tests/Platforms/iOS/TrailIOSDeviceTests",
            resources: [.copy("Fixtures")],
        ),
    )
    // Tool providers of the physical iPhone (T1-b onwards): the device's logs first. Pure Swift above the
    // `IOSDeviceServices`/`IOSDeviceLogServices` seams (no FFI here); the command runner for the host's
    // `log show` is the Simulator target's generic subprocess executor.
    products.append(.library(name: "TrailIOSDeviceTools", targets: ["TrailIOSDeviceTools"]))
    targets.append(
        .target(
            name: "TrailIOSDeviceTools",
            dependencies: [
                "TrailIOSDevice",
                "TrailIOSShared",
                "TrailIOSSimulator",
                "TrailLogging",
                "TrailRuntime",
                "TrailTools",
            ],
            path: "Sources/Platforms/iOS/TrailIOSDeviceTools",
        ),
    )
    targets.append(
        .testTarget(
            name: "TrailIOSDeviceToolsTests",
            dependencies: [
                "TrailIOSDevice",
                "TrailIOSDeviceTools",
                "TrailIOSShared",
                "TrailIOSSimulator",
                "TrailRuntime",
                "TrailTools",
            ],
            path: "Tests/Platforms/iOS/TrailIOSDeviceToolsTests",
        ),
    )
    if trailIDeviceIsBuilt {
        targets.append(
            .target(
                name: "CTrailIDevice",
                path: "native/TrailIDevice",
                exclude: ["src", "Cargo.toml", "Cargo.lock", "out"],
                sources: ["swiftpm/anchor.c"],
                publicHeadersPath: "include",
                linkerSettings: [
                    .unsafeFlags(["-L", trailIDeviceLibraryDirectory]),
                    .linkedLibrary("trail_idevice"),
                ],
            ),
        )
        targets.append(
            .target(
                name: "TrailIOSDeviceIDevice",
                dependencies: ["CTrailIDevice", "TrailIOSDevice", "TrailLogging", "TrailRuntime"],
                path: "Sources/Platforms/iOS/TrailIOSDeviceIDevice",
            ),
        )
        targets.append(
            .testTarget(
                name: "CTrailIDeviceTests",
                dependencies: ["CTrailIDevice", "TrailIOSDevice", "TrailIOSDeviceIDevice"],
                path: "Tests/Platforms/iOS/CTrailIDeviceTests",
            ),
        )
    }
#endif

// The one shared library of the executables: the daemon, the CLI and the Desktop
// app run ONE copy of this code (Trail.app/Contents/Frameworks/TrailKit.framework, or lib/libTrailKit.dylib
// in the CLI-only layout). A product of the same package never makes its executables link it, so `traild`
// and `trail` live in `Executables/`, a separate package that depends only on this product. Rule: an
// executable depends on TrailKit and nothing else. Declared on every host so `Executables` resolves
// everywhere: this list is the closure of traild and the CLI that the host builds.
var trailKitTargets: [String] = [
    "TrailLogging", "TrailInstallation", "TrailGestureGeometry", "TrailRuntime", "TrailTools", "TrailWorkspace",
    "TrailRemotePairing", "TrailAPITypes", "TrailCoreAPI", "TrailClient", "TrailMCP", "TrailDaemon", "TrailCommandLine",
    "TrailAndroidADB", "TrailAndroidShared", "TrailAndroidToolsShared", "TrailAndroidEmulator",
    "TrailAndroidEmulatorControl", "TrailAndroidEmulatorTools", "TrailAndroidDevice",
    "TrailAndroidDeviceTools",
]
#if os(macOS)
    trailKitTargets.append(contentsOf: [
        "TrailH264Encoding", "TrailMedia", "TrailScreenRecording", "TrailMirror", "TrailAppUI",
        "TrailIOSAccessibility", "TrailIOSDeviceFrame", "TrailIOSShared", "TrailIOSSimulator",
        "TrailIOSSimulatorTools", "TrailIOSDevice", "TrailIOSDeviceTools",
    ])
    if trailIDeviceIsBuilt {
        trailKitTargets.append(contentsOf: ["CTrailIDevice", "TrailIOSDeviceIDevice"])
    }
    // macOS: dynamic, so the app bundle embeds ONE TrailKit.framework. Elsewhere (Windows daemon, Linux)
    // the automatic type: SwiftPM picks the linkage for the executables, and nothing needs a framework.
    products.append(.library(name: "TrailKit", type: .dynamic, targets: trailKitTargets))
#else
    products.append(.library(name: "TrailKit", targets: trailKitTargets))
#endif

let package = Package(
    name: "Trail",
    platforms: [
        // Running minimum, not the building one: we build with Xcode 27 and the macOS 27 SDK,
        // while the daemon, the CLI, the MCP and the Desktop run on macOS 26.3 and up.
        .macOS("26.3"),
        // Trail on iPhone and iPad (`Apps/TrailRemote`) uses the client-side targets only:
        // TrailClient, TrailMedia, TrailMirror and TrailAppUI.
        .iOS(.v26),
    ],
    products: products,
    dependencies: packageDependencies,
    targets: targets,
    swiftLanguageModes: [.v6],
)
