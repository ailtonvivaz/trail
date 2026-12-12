"""Exercise the Xcode test runners in a small, dependency-free Swift package."""

import os
from pathlib import Path
import sys
import tempfile
import unittest

import ci_build
import ci_cache
import ci_test_targets as runner


@unittest.skipUnless(sys.platform == "darwin", "requires Xcode")
class BundleIntegrationTests(unittest.TestCase):
    def test_frameworks_resources_and_build_selection(self):
        manifest = """// swift-tools-version: 6.2
import PackageDescription
let package = Package(name: "Example", platforms: [.macOS(.v15)], targets: [
    .testTarget(name: "MixedTests", resources: [.copy("sample.txt")]),
    .testTarget(name: "TrailExecutableTests"),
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
@Test func regularOnly() { print("REGULAR_MARKER") }
"""
        with tempfile.TemporaryDirectory() as directory:
            original = Path.cwd()
            try:
                os.chdir(directory)
                Path("Package.swift").write_text(manifest)
                for name, source in {
                    "MixedTests": mixed,
                    "TrailExecutableTests": 'import Testing\n@Test func command() { print("COMMAND_MARKER") }',
                    "LegacyTests": "import XCTest\nfinal class Example: XCTestCase { func testExample() {} }",
                    "UnrelatedTests": '#error("Unselected target was built")',
                }.items():
                    folder = Path("Tests") / name
                    folder.mkdir(parents=True)
                    (folder / "Example.swift").write_text(source)
                Path("Tests/MixedTests/sample.txt").write_text("sample")
                products, targets = ci_build.build("MixedTests LegacyTests")
                self.assertCountEqual(targets, ["MixedTests", "LegacyTests"])
                self.assertFalse((products / "TrailExecutableTests.xctest").exists())
                for target in targets:
                    status, output = runner.run_target(target, products)
                    self.assertEqual(status, 0, output)
                    if target == "MixedTests":
                        self.assertIn("testLegacy", output)
                        self.assertEqual(output.count("REGULAR_MARKER"), 1)
                        self.assertNotIn("COMMAND_MARKER", output)
                ci_cache.omit_test_products(Path(".build"))
                self.assertFalse((products / "MixedTests.xctest").exists())
                products, targets = ci_build.build("MixedTests")
                self.assertFalse((products / "LegacyTests.xctest").exists())
                status, output = runner.run_target("MixedTests", products)
                self.assertEqual(status, 0, output)
                self.assertIn("testLegacy", output)
                self.assertEqual(output.count("REGULAR_MARKER"), 1)
                products, targets = ci_build.build("TrailExecutableTests")
                self.assertEqual(targets, ["TrailExecutableTests"])
                self.assertFalse((products / "UnrelatedTests.xctest").exists())
                status, output = runner.run_target("TrailExecutableTests", products)
                self.assertEqual(status, 0, output)
                self.assertEqual(output.count("COMMAND_MARKER"), 1)
                self.assertNotIn("REGULAR_MARKER", output)
                self.assertNotIn("testLegacy", output)
            finally:
                os.chdir(original)


if __name__ == "__main__":
    unittest.main()
