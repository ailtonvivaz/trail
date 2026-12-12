from io import StringIO
import json
import os
from pathlib import Path
import unittest
from unittest.mock import patch

import ci_build
import ci_gate
import ci_impact as ci


def results(plan, graph):
    outputs = {"plan": json.dumps(plan)}
    jobs = {key: {"result": "success" if plan[key] == "run" else "skipped"} for key in ci.JOBS}
    jobs["executables"]["outputs"] = {"command": "success" if plan["command"] == "run" else "skipped"}
    jobs["changes"] = {"result": "success", "outputs": {"graph": "true" if graph else "false", "pins": "success"}}
    jobs["graph"] = {"result": "success" if graph else "skipped", "outputs": {}}
    jobs["graph" if graph else "changes"]["outputs"].update(outputs)
    return jobs


@patch("builtins.print")
class GateTests(unittest.TestCase):
    def test_repository_checks_must_run_even_when_the_process_succeeds(self, _):
        cases = [f'<testcase classname="RepositoryTests.{suite}" name="{name}()"/>'
                 for suite, name in (key.split(".") for key in sorted(ci_gate.REPOSITORY_CHECKS))]
        ci_gate.check_repository(StringIO("<testsuite>" + "".join(cases) + "</testsuite>"))
        for absent in ("", "<skipped/>", "<failure/>", "<error/>"):
            replacement = cases[0].replace("/>", f">{absent}</testcase>") if absent else ""
            xml = "<testsuite>" + replacement + "".join(cases[1:]) + "</testsuite>"
            with self.subTest(absent=absent), self.assertRaisesRegex(ValueError, "repository checks"):
                ci_gate.check_repository(StringIO(xml))

    def test_valid_full_partial_and_light_runs(self, _):
        ci_gate.check(results(ci.FULL, False), "push")
        ci_gate.check(results(ci.FULL, False), "workflow_dispatch")
        ci_gate.check(results(ci.plan([]), False), "pull_request")
        ci_gate.check(results(ci.plan(["repository", "catalogs", "tools"]), False), "pull_request")
        ci_gate.check(results(ci.plan(["tests", "executables"], "One"), True), "pull_request")

    def test_unexpected_results(self, _):
        for name in [*ci.JOBS, "changes", "graph"]:
            for status in ["failure", "cancelled", "skipped", ""]:
                jobs = results(ci.FULL, True)
                jobs[name]["result"] = status
                with self.subTest(name=name, status=status), self.assertRaises(ValueError):
                    ci_gate.check(jobs, "pull_request")

    def test_missing_command_or_selection(self, _):
        for status in ("skipped", "failure", ""):
            jobs = results(ci.FULL, False)
            jobs["changes"]["outputs"]["pins"] = status
            with self.assertRaisesRegex(ValueError, "pin verification"):
                ci_gate.check(jobs, "pull_request")
        jobs = results(ci.FULL, False)
        jobs["executables"]["outputs"]["command"] = "skipped"
        with self.assertRaises(ValueError):
            ci_gate.check(jobs, "pull_request")
        with self.assertRaises(ValueError):
            ci_gate.check(results(ci.plan(["tests"]), True), "pull_request")
        for invalid in [ci.plan([], "One"), ci.plan([], command=True)]:
            with self.assertRaises(ValueError):
                ci_gate.check(results(invalid, False), "pull_request")
        for event in ["push", "workflow_dispatch"]:
            with self.assertRaises(ValueError):
                ci_gate.check(results(ci.plan([]), False), event)


class BuildTests(unittest.TestCase):
    @patch.dict(os.environ, {"PATH": "/usr/bin", "HOME": "/Users/dev", "DEVELOPER_DIR": "/Developer",
                            "GITHUB_OUTPUT": "volatile", "GITHUB_RUN_ID": "123", "GH_TOKEN": "secret"}, clear=True)
    def test_manifest_inputs_are_stable_and_track_optional_library(self):
        with patch("ci_build.Path.is_file", return_value=False):
            before = ci_build.swift_environment()
            os.environ.update(GITHUB_OUTPUT="other", GITHUB_RUN_ID="456")
            self.assertEqual(ci_build.swift_environment(), before)
        self.assertEqual(before, {"PATH": "/usr/bin", "HOME": "/Users/dev", "DEVELOPER_DIR": "/Developer",
                                  "TRAIL_CI_IDEVICE": "False"})
        with patch("ci_build.Path.is_file", return_value=True):
            self.assertNotEqual(ci_build.swift_environment(), before)

    @patch("ci_build.os.access", return_value=True)
    @patch("ci_build.Path.is_file", return_value=True)
    @patch("ci_build.subprocess.check_output")
    @patch("ci_build.subprocess.run")
    def test_executables_and_all_subprocess_bundles_share_a_single_build(self, run, output, *_):
        output.side_effect = [json.dumps({"targets": [
            {"name": "AdditionalTests", "type": "test"},
            {"name": "TrailExecutableTests", "type": "test"},
        ]}), "/products"]
        scratch = Path(".build").resolve()
        path, targets = ci_build.build("all", executables=True, scratch=scratch)
        self.assertEqual(targets, ["AdditionalTests", "TrailExecutableTests"])
        self.assertEqual(path, Path("/products"))
        run.assert_called_once_with(["swift", "build", "--package-path", "Executables",
                                     "--scratch-path", str(scratch), "--manifest-cache", "local",
                                     "--force-resolved-versions", "--disable-index-store",
                                     "-debug-info-format", "none", "--build-tests"],
                                    check=True, env=ci_build.swift_environment())
        self.assertIn(str(scratch), output.call_args.args[0])

    @patch("ci_build.subprocess.check_output", return_value='{"targets":[]}')
    @patch("ci_build.subprocess.run")
    def test_subprocess_target_is_required(self, *_):
        with self.assertRaisesRegex(ValueError, "TrailExecutableTests"):
            ci_build.build("all", executables=True)

    @patch("ci_build.Path.is_file", return_value=False)
    @patch("ci_build.subprocess.check_output", return_value="/missing")
    @patch("ci_build.subprocess.run")
    def test_smoke_only_still_requires_the_binaries(self, run, *_):
        with self.assertRaises(FileNotFoundError):
            ci_build.build("skip", executables=True)
        self.assertNotIn("--build-tests", run.call_args.args[0])

    @patch("ci_build.Path.is_file", return_value=True)
    @patch("ci_build.subprocess.check_output", return_value="/bin")
    @patch("ci_build.subprocess.run")
    def test_each_selected_target_is_built_separately(self, run, *_):
        self.assertEqual(ci_build.build("One Two")[1], ["One", "Two"])
        self.assertEqual([c.args[0][-2:] for c in run.call_args_list],
                         [["--target", "One"], ["--target", "Two"]])

    @patch("ci_build.subprocess.check_output", side_effect=[
        '{"targets":[{"name":"One","type":"test"},{"name":"Other","type":"regular"}]}', "/missing"])
    @patch("ci_build.subprocess.run")
    def test_full_build_requires_all_declared_bundles(self, run, _):
        with self.assertRaisesRegex(FileNotFoundError, "One.xctest"):
            ci_build.build("all")
        self.assertEqual(run.call_args.args[0][-1], "--build-tests")


if __name__ == "__main__":
    unittest.main()
