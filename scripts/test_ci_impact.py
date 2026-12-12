import os
import subprocess
import unittest
from unittest.mock import patch

import ci_impact as ci


def graph():
    def target(name, folder, *dependencies):
        return dict(name=name, type="test" if name.endswith("Tests") else "library",
                    path=folder + "/" + name, target_dependencies=list(dependencies or (("Leaf",) if name.endswith("Tests") else ())))

    return dict(products=[dict(name="TrailKit", targets=["TrailCommandLine", "TrailDaemon"])],
                targets=[
                    target("Leaf", "Sources/Core"),
                    target("TrailRuntime", "Sources/Core"),
                    target("TrailClient", "Sources/Client"),
                    target("TrailMCP", "Sources/Client", "TrailClient"),
                    target("TrailCommandLine", "Sources/Client", "TrailMCP"),
                    target("TrailDaemon", "Sources/Server", "TrailRuntime"),
                    target("Support", "Tests/Support"),
                    target("TrailClientTests", "Tests/Client", "TrailClient"),
                    target("TrailAppUITests", "Tests/Client"),
                    target("TrailLoggingTests", "Tests/Core"),
                    target("TrailRuntimeTests", "Tests/Core", "TrailRuntime", "Support"),
                    target("TrailDaemonTests", "Tests/Server", "TrailDaemon", "Support"),
                    target("TrailCLITests", "Tests/Client", "TrailCommandLine"),
                    target("TrailIOSSharedTests", "Tests/Platforms"),
                    target("TrailIOSSimulatorToolsTests", "Tests/Platforms"),
                ])


class ImpactTests(unittest.TestCase):
    def test_paths(self):
        for path, expected in [
            ("README.md", ci.plan([])),
            ("scripts/bench-ab.py", ci.plan(["tools"])),
            ("Sources/Core/CLAUDE.md", ci.plan(["guides"])),
            ("scripts/check-agents-md.sh", ci.plan(["guides"])),
            ("scripts/test_xcstrings.py", ci.plan(["catalogs", "tools"])),
            ("Apps/TrailRemote/Resources/InfoPlist.xcstrings", ci.plan(["catalogs", "tools"])),
            ("Apps/TrailDesktop/Resources/Localizable.xcstrings",
             ci.plan(["catalogs", "tools", "tests"], "TrailAppUITests")),
            ("Apps/TrailDesktop/Sources/Main.swift", ci.plan(["tests"], "TrailLoggingTests")),
            ("Executables/Sources/traild/Main.swift", ci.plan(["executables"])),
            ("Executables/Sources/trail/Main.swift", ci.plan(["executables"], command=True)),
            ("Tests/Client/TrailCLITests/Other.swift", ci.plan(["tests"], "TrailCLITests")),
            ("Tests/Client/TrailCLITests/TrailMCPCommandTests.swift",
             ci.plan(["tests", "executables"], "TrailCLITests", True)),
            ("Tests/Support/Support/Fake.swift", ci.plan(["tests"], "TrailDaemonTests TrailRuntimeTests")),
            ("Tests/Support/pairing-sas-vectors.json", ci.plan(["tests"], "TrailClientTests TrailDaemonTests")),
            ("Tests/Fixtures/CrashReports/ios-simulator/report.ips",
             ci.plan(["tests"], "TrailIOSSharedTests TrailIOSSimulatorToolsTests")),
            ("Tests/Core/TrailRuntimeTests/Fixtures/a.md", ci.plan(["tests"], "TrailRuntimeTests")),
            ("Sources/Core/TrailRuntime/Removed.swift",
             ci.plan(["tests", "executables"], "TrailDaemonTests TrailLoggingTests TrailRuntimeTests")),
            ("Sources/Client/TrailClient/Models/TrailClientModels.swift",
             ci.plan(["tests", "executables"], "TrailCLITests TrailClientTests TrailLoggingTests TrailRuntimeTests", True)),
        ]:
            with self.subTest(path=path):
                self.assertEqual(ci.select([path], graph)[0], expected)

    @patch.dict(os.environ, BASE_SHA="base", GITHUB_SHA="head")
    def test_moved_and_removed_command_extensions_still_run_against_the_binary(self):
        old = ci.CLI_TESTS + "Old.swift"
        new = ci.CLI_TESTS + "New.swift"
        for path in [old, new]:
            with patch.object(ci, "changed_files", return_value=[path]), patch.object(
                subprocess, "check_output", side_effect=[f"base:{old}\0".encode(), f"head:{new}\0".encode()]
            ):
                self.assertEqual(ci.detect("pull_request", graph)[0],
                                 ci.plan(["tests", "executables"], "TrailCLITests", True))

    def test_graph_is_only_requested_for_swift_inputs(self):
        self.assertIsNone(ci.select(["Tests/Support/Support/Fake.swift"])[0])
        self.assertEqual(ci.select(["AGENTS.md", "scripts/xcstrings.py"])[0],
                         ci.plan(["guides", "tools", "catalogs"]))

    def test_complete_when_uncertain(self):
        for path in ["Package.swift", "Executables/Package.resolved", ".github/workflows/ci.yml",
                     "Contracts/README.md", "Tests/Fixtures/new/file", "unknown",
                     "Sources/Core/TrailRuntime/openapi.yaml", "Tests/Unknown/deleted.swift"]:
            with self.subTest(path=path), patch.object(ci, "changed_files", return_value=["README.md", path]), \
                    patch.dict(os.environ, BASE_SHA="base", GITHUB_SHA="head"):
                self.assertEqual(ci.detect("pull_request", graph)[0], ci.FULL)
        for event in ("push", "workflow_dispatch", "new_event"):
            self.assertEqual(ci.detect(event, graph)[0], ci.FULL)
        self.assertEqual(ci.select([])[0], ci.FULL)

    @patch.dict(os.environ, BASE_SHA="a" * 40, GITHUB_SHA="b" * 40)
    def test_diff_errors_incomplete_graph_and_unknown_dependencies(self):
        with patch.object(subprocess, "check_output", side_effect=OSError):
            self.assertEqual(ci.detect("pull_request", graph)[0], ci.FULL)
        broken = graph()
        broken["targets"][1]["target_dependencies"] = ["Missing"]
        with patch.object(ci, "changed_files", return_value=["Sources/Client/TrailClient/File.swift"]):
            for value in [broken, {}, None, {"targets": []}]:
                self.assertEqual(ci.detect("pull_request", lambda: value)[0], ci.FULL)

    def test_move_and_delete_keep_both_owners_even_with_unusual_filenames(self):
        diff = (b":100644 000000 abc 000 D\0Tests/Core/TrailRuntimeTests/old\nname.swift\0"
                b":000000 100644 000 abc A\0Tests/Client/TrailCLITests/new name.swift\0")
        with patch.object(subprocess, "check_output", side_effect=["a" * 40, diff]) as git:
            paths = ci.changed_files("a" * 40, "b" * 40)
            self.assertIn("--no-renames", git.call_args.args[0])
        self.assertEqual(ci.select(paths, graph)[0], ci.plan(["tests"], "TrailCLITests TrailRuntimeTests"))


if __name__ == "__main__":
    unittest.main()
