# Tests

The tests of the Swift packages mirror the source targets. The daemon, the CLI and the MCP server have theirs in each
crate of `rust/crates`, which also reads `Tests/Fixtures` and `Tests/Support`.

The standalone `Repository` package checks source boundaries, protocol versions and shared catalog keys.
It needs only Swift 6.2 or later on Linux or macOS. To check a catalog change locally, run
`swift test --package-path Tests/Repository --filter CanvasCatalogParityTests`.
