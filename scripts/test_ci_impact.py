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

    return dict(products=[dict(name="TrailKit", targets=["TrailClient", "TrailMirror"])],
                targets=[
                    target("Leaf", "Sources/Core"),
                    target("TrailIcons", "Sources/Client"),
                    target("TrailLogging", "Sources/Core"),
                    target("TrailInstallation", "Sources/Core", "TrailLogging"),
                    target("TrailClient", "Sources/Client", "TrailInstallation"),
                    target("TrailAgentSetup", "Sources/Client"),
                    target("TrailMedia", "Sources/Media"),
                    target("TrailMirror", "Sources/Client", "TrailClient", "TrailMedia", "TrailIcons"),
                    target("TrailAppUI", "Sources/Client", "TrailMirror"),
                    target("Support", "Tests/Support"),
                    target("TrailAppUITests", "Tests/Client", "TrailAppUI"),
                    target("TrailLoggingTests", "Tests/Core", "TrailLogging"),
                    target("TrailInstallationTests", "Tests/Core", "TrailInstallation", "Support"),
                    target("TrailClientTests", "Tests/Client", "TrailClient", "Support"),
                    target("TrailAgentSetupTests", "Tests/Client", "TrailAgentSetup"),
                    target("TrailMirrorTests", "Tests/Client", "TrailMirror"),
                    target("TrailMediaTests", "Tests/Media", "TrailMedia"),
                ])


class ImpactTests(unittest.TestCase):
    def test_paths(self):
        for path, expected in [
            ("README.md", ci.plan([])),
            (".github/workflows/issue-claims.yml", ci.plan(["tools"])),
            ("scripts/issue_claims.py", ci.plan(["tools"])),
            ("scripts/test_issue_claims.py", ci.plan(["tools"])),
            (".github/workflows/outside-approval.yml", ci.plan(["tools"])),
            (".github/workflows/outside-review.yml", ci.plan(["tools"])),
            ("scripts/outside_approval.py", ci.plan(["tools"])),
            ("scripts/test_outside_approval.py", ci.plan(["tools"])),
            ("scripts/bench-ab.py", ci.plan(["tools"])),
            ("scripts/ci-listener-smoke.sh", ci.plan(["tools", "rust"])),
            ("scripts/test_ci_listener_smoke.py", ci.plan(["tools"])),
            ("scripts/ci-deployment-target-gate.sh", ci.plan(["rust"])),
            ("scripts/build-rust.sh", ci.plan(["rust"])),
            (".github/workflows/packages.yml", ci.plan(["tools"])),
            ("scripts/install.sh", ci.plan(["tools"])),
            ("scripts/test_install.py", ci.plan(["tools"])),
            ("scripts/test-install.ps1", ci.plan(["tools"])),
            ("Design/Icons/README.md", ci.plan([])),
            ("Design/Icons/usb.svg", ci.plan(["repository", "rust", "tests"], "TrailAppUITests TrailMirrorTests")),
            ("rust/crates/trail-icons/src/lib.rs",
             ci.plan(["repository", "tools", "rust", "tests"], "TrailAppUITests TrailMirrorTests")),
            ("scripts/build-icons.sh", ci.plan(["tests"], "TrailAppUITests TrailMirrorTests")),
            ("Plugins/TrailIconsPlugin/plugin.swift", ci.plan(["tests"], "TrailAppUITests TrailMirrorTests")),
            ("Sources/Core/CLAUDE.md", ci.plan(["guides"])),
            ("rust/AGENTS.md", ci.plan(["guides"])),
            ("scripts/check-agents-md.sh", ci.plan(["guides"])),
            ("scripts/test_xcstrings.py", ci.plan(["catalogs", "tools"])),
            ("Apps/TrailMobile/Resources/InfoPlist.xcstrings", ci.plan(["catalogs", "tools"])),
            ("rust/crates/trail-mcp/src/server.rs", ci.plan(["repository", "tools", "rust"])),
            ("native/TrailIDevice/src/lib.rs", ci.plan(["repository", "tools", "rust"])),
            ("Tests/Fixtures/CrashReports/ios-simulator/report.ips", ci.plan(["repository", "tools", "rust"])),
            ("skills/trail/SKILL.md", ci.plan(["tests", "rust"], "TrailAgentSetupTests")),
            ("Tests/Client/TrailClientTests/Other.swift", ci.plan(["tests"], "TrailClientTests")),
            ("Tests/Support/Support/Fake.swift", ci.plan(["tests"], "TrailClientTests TrailInstallationTests")),
            ("Tests/Support/pairing-sas-vectors.json", ci.plan(["tests", "rust"], "TrailClientTests")),
            ("Tests/Media/TrailMediaTests/Fixtures/a.md", ci.plan(["tests"], "TrailMediaTests")),
            ("Sources/Client/TrailClient/Models/TrailClientModels.swift",
             ci.plan(["repository", "tests"], "TrailAppUITests TrailClientTests TrailMirrorTests")),
            ("Sources/Media/TrailMedia/Removed.swift",
             ci.plan(["repository", "tests", "rust"], "TrailAppUITests TrailMediaTests TrailMirrorTests")),
            ("Sources/Core/TrailLogging/Logger.swift",
             ci.plan(["repository", "tests", "rust"],
                     "TrailAppUITests TrailClientTests TrailInstallationTests TrailLoggingTests TrailMirrorTests")),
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
            ("Apps/TrailMobile/Resources/Localizable.xcstrings", ci.plan(["repository", "catalogs", "tools"])),
            ("Apps/TrailDesktop/Sources/Views/Main.swift", ci.plan(["repository"])),
            ("Tests/Repository/Checks/PlatformBoundaryTests.swift", ci.plan(["repository"])),
        ]:
            with self.subTest(path=path):
                self.assertEqual(ci.select([path])[0], expected)

    @patch.dict(os.environ, BASE_SHA="a" * 40, GITHUB_SHA="b" * 40)
    def test_deleted_repository_check_and_renamed_sources_keep_their_checks(self):
        removed = b":100644 000000 abc 000 D\0Tests/Repository/Checks/R1ArchitectureContractTests.swift\0"
        added = b":000000 100644 000 abc A\0Tests/Core/TrailLoggingTests/New.swift\0"
        with patch.object(subprocess, "check_output", side_effect=["a" * 40, removed]):
            self.assertEqual(ci.detect("pull_request", None)[0], ci.plan(["repository"]))
        with patch.object(subprocess, "check_output", side_effect=["a" * 40, removed + added]):
            self.assertEqual(ci.detect("pull_request", graph)[0],
                             ci.plan(["repository", "tests"], "TrailLoggingTests"))

    def test_summary_names_the_selected_bundles(self):
        for result, expected in [
            (ci.plan([]), "none"),
            (ci.plan(["rust"]), "none"),
            (ci.plan(["tests"], "TrailClientTests"), "TrailClientTests"),
            (ci.plan(["repository"]), "RepositoryTests"),
            (ci.FULL, "all root bundles, RepositoryTests"),
        ]:
            with self.subTest(result=result):
                summary = StringIO()
                ci.write_summary(result, "Selection", summary)
                self.assertIn(f"| Repository contracts | {result['repository']} |", summary.getvalue())
                self.assertIn(f"Test bundles — {expected}\n", summary.getvalue())

    def test_graph_is_only_requested_for_swift_inputs(self):
        self.assertIsNone(ci.select(["Tests/Support/Support/Fake.swift"])[0])
        self.assertIsNone(ci.select(["Design/Icons/usb.svg"])[0])
        self.assertIsNone(ci.select(["rust/crates/trail-icons/src/apple.rs"])[0])
        self.assertEqual(ci.select(["AGENTS.md", "scripts/xcstrings.py"])[0],
                         ci.plan(["guides", "tools", "catalogs"]))

    def test_a_missing_icon_dependency_keeps_full_checks_even_with_other_test_bundles(self):
        broken = graph()
        mirror = next(target for target in broken["targets"] if target["name"] == "TrailMirror")
        mirror["target_dependencies"].remove("TrailIcons")
        paths = ["Design/Icons/usb.svg", "Tests/Client/TrailClientTests/Other.swift"]
        with patch.object(ci, "changed_files", return_value=paths), \
                patch.dict(os.environ, BASE_SHA="base", GITHUB_SHA="head"):
            self.assertEqual(ci.detect("pull_request", lambda: broken)[0], ci.FULL)

    def test_complete_when_uncertain(self):
        for path in ["Package.swift", "Tests/Repository/Package.swift",
                     "Tests/Repository/Unknown.swift", ".github/workflows/ci.yml",
                     "Contracts/README.md", "unknown",
                     "Sources/Core/TrailAPITypes/openapi.yaml", "Tests/Unknown/deleted.swift"]:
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
        diff = (b":100644 000000 abc 000 D\0Tests/Core/TrailLoggingTests/old\nname.swift\0"
                b":000000 100644 000 abc A\0Tests/Client/TrailClientTests/new name.swift\0")
        with patch.object(subprocess, "check_output", side_effect=["a" * 40, diff]) as git:
            paths = ci.changed_files("a" * 40, "b" * 40)
            self.assertIn("--no-renames", git.call_args.args[0])
        self.assertEqual(ci.select(paths, graph)[0], ci.plan(["tests"], "TrailClientTests TrailLoggingTests"))


if __name__ == "__main__":
    unittest.main()
