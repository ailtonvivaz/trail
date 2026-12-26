// swift-tools-version: 6.2

import PackageDescription

// RealityKit has no interface outside Swift: this library draws a foldable's 3D model for the Rust
// daemon, which loads it into its own process and calls it through C functions.
let package = Package(
    name: "TrailFoldDrawing",
    platforms: [.macOS("26.3")],
    products: [.library(name: "TrailFoldDrawing", type: .dynamic, targets: ["TrailFoldDrawing"])],
    dependencies: [.package(name: "Trail", path: "../../..")],
    targets: [
        .target(name: "TrailFoldDrawing", dependencies: [.product(name: "TrailMedia", package: "Trail")]),
    ],
    swiftLanguageModes: [.v6],
)
