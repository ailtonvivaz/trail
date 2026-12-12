from io import StringIO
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
                    target("TrailLogging", "Sources/Core"),
                    target("TrailAndroidEmulator", "Sources/Platforms/Android", "TrailRuntime"),
                    target("TrailClient", "Sources/Client"),
                    target("TrailMCP", "Sources/Client", "TrailClient"),
                    target("TrailCommandLine", "Sources/Client", "TrailMCP"),
                    target("TrailDaemon", "Sources/Server", "TrailRuntime"),
                    target("Support", "Tests/Support"),
                    target("TrailClientTests", "Tests/Client", "TrailClient"),
                    target("TrailAppUITests", "Tests/Client"),
                    target("TrailLoggingTests", "Tests/Core", "TrailLogging"),
                    target("TrailAndroidEmulatorTests", "Tests/Platforms/Android", "TrailAndroidEmulator"),
                    target("TrailRuntimeTests", "Tests/Core", "TrailRuntime", "Support"),
                    target("TrailDaemonTests", "Tests/Server", "TrailDaemon", "Support"),
                    target("TrailCLITests", "Tests/Client", "TrailCommandLine"),
                    target("TrailMCPTests", "Tests/Client", "TrailMCP"),
                    target("TrailIOSSharedTests", "Tests/Platforms"),
                    target("TrailIOSSimulatorToolsTests", "Tests/Platforms"),
                ])


class ImpactTests(unittest.TestCase):
    def test_paths(self):
        for path, expected in [
            ("README.md", ci.plan([])),
            ("scripts/bench-ab.py", ci.plan(["tools"])),
            ("scripts/ci-listener-smoke.sh", ci.plan(["tools", "executables"])),
            ("scripts/test_ci_listener_smoke.py", ci.plan(["tools"])),
            ("scripts/ci-deployment-target-gate.sh", ci.plan(["executables"])),
            ("Sources/Core/CLAUDE.md", ci.plan(["guides"])),
            ("scripts/check-agents-md.sh", ci.plan(["guides"])),
            ("scripts/test_xcstrings.py", ci.plan(["catalogs", "tools"])),
            ("Apps/TrailRemote/Resources/InfoPlist.xcstrings", ci.plan(["catalogs", "tools"])),
            ("Executables/Sources/traild/Main.swift", ci.plan(["executables"])),
            ("Executables/Sources/trail/Main.swift", ci.plan(["executables"], command=True)),
            ("Executables/Tests/TrailExecutableTests/TrailMCPCommandTests.swift",
             ci.plan(["executables"], command=True)),
            ("Executables/Tests/TrailExecutableTests/Fixtures/request.json",
             ci.plan(["executables"], command=True)),
            ("Executables/Tests/TrailExecutableTests/CLAUDE.md",
             ci.plan(["guides", "executables"], command=True)),
            ("Tests/Client/TrailCLITests/Other.swift", ci.plan(["tests"], "TrailCLITests")),
            ("Tests/Client/TrailCLITests/TrailMCPCommandTests.swift",
             ci.plan(["tests"], "TrailCLITests")),
            ("Tests/Client/TrailMCPTests/ServerTests.swift", ci.plan(["tests"], "TrailMCPTests")),
            ("Sources/Client/TrailMCP/Server.swift",
             ci.plan(["repository", "tests", "executables"], "TrailCLITests TrailMCPTests", True)),
            ("Sources/Client/TrailCommandLine/Main.swift",
             ci.plan(["repository", "tests", "executables"], "TrailCLITests", True)),
            ("Tests/Support/Support/Fake.swift", ci.plan(["tests"], "TrailDaemonTests TrailRuntimeTests")),
            ("Tests/Support/pairing-sas-vectors.json", ci.plan(["tests"], "TrailClientTests TrailDaemonTests")),
            ("Tests/Fixtures/CrashReports/ios-simulator/report.ips",
             ci.plan(["tests"], "TrailIOSSharedTests TrailIOSSimulatorToolsTests")),
            ("Tests/Core/TrailRuntimeTests/Fixtures/a.md", ci.plan(["tests"], "TrailRuntimeTests")),
            ("Sources/Core/TrailLogging/Logger.swift",
             ci.plan(["repository", "tests"], "TrailLoggingTests")),
            ("Sources/Platforms/Android/TrailAndroidEmulator/Adapter.swift",
             ci.plan(["repository", "tests"], "TrailAndroidEmulatorTests")),
            ("Sources/Core/TrailRuntime/Removed.swift",
             ci.plan(["repository", "tests", "executables"],
                     "TrailAndroidEmulatorTests TrailDaemonTests TrailRuntimeTests")),
            ("Sources/Client/TrailClient/Models/TrailClientModels.swift",
             ci.plan(["repository", "tests", "executables"],
                     "TrailCLITests TrailClientTests TrailMCPTests", True)),
        ]:
            with self.subTest(path=path):
                self.assertEqual(ci.select([path], graph)[0], expected)

    def test_only_the_complete_root_selection_uses_one_build_for_all_tests(self):
        paths = {t["name"]: t["path"] + "/Case.swift" for t in graph()["targets"] if t["type"] == "test"}
        self.assertEqual(ci.select(list(paths.values()), graph)[0], ci.plan(["tests"], "all"))
        for omitted in paths:
            with self.subTest(omitted=omitted):
                selected = sorted(paths.keys() - {omitted})
                self.assertEqual(ci.select([paths[name] for name in selected], graph)[0],
                                 ci.plan(["tests"], " ".join(selected)))

    def test_repository_contract_inputs_do_not_need_the_root_graph(self):
        for path, expected in [
            ("Apps/TrailDesktop/Resources/Localizable.xcstrings", ci.plan(["repository", "catalogs", "tools"])),
            ("Apps/TrailRemote/Resources/Localizable.xcstrings", ci.plan(["repository", "catalogs", "tools"])),
            ("Apps/TrailDesktop/Sources/Views/Main.swift", ci.plan(["repository"])),
            ("Tests/Repository/Checks/PlatformBoundaryTests.swift", ci.plan(["repository"])),
        ]:
            with self.subTest(path=path):
                self.assertEqual(ci.select([path])[0], expected)

    @patch.dict(os.environ, BASE_SHA="a" * 40, GITHUB_SHA="b" * 40)
    def test_deleted_repository_check_and_renamed_sources_keep_their_checks(self):
        removed = b":100644 000000 abc 000 D\0Tests/Repository/Checks/R1ArchitectureContractTests.swift\0"
        added = b":000000 100644 000 abc A\0Tests/Core/TrailRuntimeTests/New.swift\0"
        with patch.object(subprocess, "check_output", side_effect=["a" * 40, removed]):
            self.assertEqual(ci.detect("pull_request", None)[0], ci.plan(["repository"]))
        with patch.object(subprocess, "check_output", side_effect=["a" * 40, removed + added]):
            self.assertEqual(ci.detect("pull_request", graph)[0],
                             ci.plan(["repository", "tests"], "TrailRuntimeTests"))

    @patch.dict(os.environ, BASE_SHA="a" * 40, GITHUB_SHA="b" * 40)
    def test_executable_test_removal_and_moves_use_both_paths(self):
        removed = b":100644 000000 abc 000 D\0Executables/Tests/TrailExecutableTests/Old.swift\0"
        for added, expected in [
            (b"", ci.plan(["executables"], command=True)),
            (b":000000 100644 000 abc A\0Executables/Tests/TrailExecutableTests/New.swift\0",
             ci.plan(["executables"], command=True)),
            (b":000000 100644 000 abc A\0Tests/Client/TrailCLITests/New.swift\0",
             ci.plan(["tests", "executables"], "TrailCLITests", True)),
        ]:
            with self.subTest(added=added), patch.object(
                subprocess, "check_output", side_effect=["a" * 40, removed + added]
            ):
                self.assertEqual(ci.detect("pull_request", graph if expected["targets"] else None)[0], expected)

    def test_summary_names_the_selected_bundles_from_all_packages(self):
        for result, expected in [
            (ci.plan([]), "none"),
            (ci.plan(["executables"], command=True), "TrailExecutableTests"),
            (ci.plan(["tests"], "TrailCLITests"), "TrailCLITests"),
            (ci.plan(["tests", "executables"], "TrailCLITests", True), "TrailCLITests, TrailExecutableTests"),
            (ci.plan(["repository"]), "RepositoryTests"),
            (ci.FULL, "all root bundles, RepositoryTests, TrailExecutableTests"),
        ]:
            with self.subTest(result=result):
                summary = StringIO()
                ci.write_summary(result, "Selection", summary)
                self.assertIn(f"| Repository contracts | {result['repository']} |", summary.getvalue())
                self.assertIn(f"Test bundles — {expected}\n", summary.getvalue())

    def test_graph_is_only_requested_for_swift_inputs(self):
        self.assertIsNone(ci.select(["Tests/Support/Support/Fake.swift"])[0])
        self.assertEqual(ci.select(["AGENTS.md", "scripts/xcstrings.py"])[0],
                         ci.plan(["guides", "tools", "catalogs"]))

    def test_complete_when_uncertain(self):
        for path in ["Package.swift", "Executables/Package.resolved", "Tests/Repository/Package.swift",
                     "Tests/Repository/Unknown.swift", ".github/workflows/ci.yml",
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
