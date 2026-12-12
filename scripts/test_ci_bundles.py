"""Exercise the Xcode test runners in a small, dependency-free Swift package."""

import os
from pathlib import Path
import sys
import tempfile
import unittest

import ci_build
import ci_test_targets as runner


@unittest.skipUnless(sys.platform == "darwin", "requires Xcode")
class BundleIntegrationTests(unittest.TestCase):
    def test_frameworks_filters_resources_and_build_selection(self):
        manifest = """// swift-tools-version: 6.2
import PackageDescription
let package = Package(name: "Example", platforms: [.macOS(.v15)], targets: [
    .testTarget(name: "TrailCLITests", resources: [.copy("sample.txt")]),
    .testTarget(name: "ModernTests"),
    .testTarget(name: "LegacyTests"),
    .testTarget(name: "UnrelatedTests"),
])
"""
        mixed = """
import Foundation
import Testing
import XCTest

final class Legacy: XCTestCase {
    func testLegacy() { XCTAssertNotNil(Bundle.module.url(forResource: "sample", withExtension: "txt")) }
}
@Suite struct TrailMCPCommandTests {
    @Test func commandOnly() { print("COMMAND_MARKER") }
}
@Test func regularOnly() { print("REGULAR_MARKER") }
"""
        with tempfile.TemporaryDirectory() as directory:
            original = Path.cwd()
            try:
                os.chdir(directory)
                Path("Package.swift").write_text(manifest)
                for name, source in {
                    "TrailCLITests": mixed,
                    "ModernTests": "import Testing\n@Test func example() {}",
                    "LegacyTests": "import XCTest\nfinal class Example: XCTestCase { func testExample() {} }",
                    "UnrelatedTests": '#error("Unselected target was built")',
                }.items():
                    folder = Path("Tests") / name
                    folder.mkdir(parents=True)
                    (folder / "Example.swift").write_text(source)
                Path("Tests/TrailCLITests/sample.txt").write_text("sample")
                products, targets = ci_build.build("TrailCLITests ModernTests LegacyTests")
                self.assertFalse((products / "UnrelatedTests.xctest").exists())
                for target in targets:
                    status, output = runner.run_target(target, products, False)
                    self.assertEqual(status, 0, output)
                    if target == "TrailCLITests":
                        self.assertIn("testLegacy", output)
                        self.assertEqual(output.count("REGULAR_MARKER"), 1)
                        self.assertNotIn("COMMAND_MARKER", output)
                status, output = runner.run_target("TrailCLITests", products, True)
                self.assertEqual(status, 0, output)
                self.assertEqual(output.count("COMMAND_MARKER"), 1)
                self.assertNotIn("REGULAR_MARKER", output)
                self.assertNotIn("testLegacy", output)
            finally:
                os.chdir(original)


if __name__ == "__main__":
    unittest.main()
