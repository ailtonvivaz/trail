# Tests

The package tests mirror the source targets and share deterministic test support.
They never call a Node implementation as a dependency. Comparisons treat one as a black box.

The standalone `Repository` package checks source boundaries, protocol versions and shared catalog keys.
It needs only Swift 6.2 or later on Linux or macOS. To check a catalog change locally, run
`swift test --package-path Tests/Repository --filter CanvasCatalogParityTests`.
