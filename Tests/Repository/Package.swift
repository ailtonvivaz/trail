// swift-tools-version: 6.2
import PackageDescription

// These tests read the repository and run without building the product or the Apple SDKs.
let package = Package(
    name: "RepositoryChecks",
    platforms: [.macOS(.v15)],
    targets: [.testTarget(name: "RepositoryTests", path: "Checks")]
)
