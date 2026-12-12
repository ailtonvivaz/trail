// swift-tools-version: 6.2

import PackageDescription

// The two executables Trail ships, `traild` (the daemon) and `trail` (the CLI + MCP). They link ONE shared
// dynamic library, `TrailKit`, from the parent package, never the targets: a target in the same package
// would link statically and every executable would carry its own copy.
// The rpaths are macOS-only (Windows and Linux link the library statically); they find the library in `Trail.app/Contents/Frameworks` (app bundle) and `lib/` (CLI-only layout).
let rpaths: [LinkerSetting] = [
    .unsafeFlags([
        "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
        "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../lib",
    ], .when(platforms: [.macOS]))
]

let package = Package(
    name: "Executables",
    platforms: [.macOS("26.3")],
    products: [
        .executable(name: "traild", targets: ["traild"]),
        .executable(name: "trail", targets: ["trail"]),
    ],
    dependencies: [.package(name: "Trail", path: "..")],
    targets: [
        .executableTarget(
            name: "traild",
            dependencies: [.product(name: "TrailKit", package: "Trail")],
            linkerSettings: rpaths,
        ),
        .executableTarget(
            name: "trail",
            dependencies: [.product(name: "TrailKit", package: "Trail")],
            linkerSettings: rpaths,
        ),
    ],
    swiftLanguageModes: [.v6],
)

#if os(macOS)
    // Exercise the built CLI as a subprocess without linking TrailKit into the test bundle.
    package.targets.append(.testTarget(name: "TrailExecutableTests"))
#endif
