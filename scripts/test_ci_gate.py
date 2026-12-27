from io import StringIO
import json
import os
import unittest
from unittest.mock import patch

import ci_build
import ci_gate
import ci_impact as ci


def results(plan, graph):
    outputs = {"plan": json.dumps(plan)}
    jobs = {key: {"result": "success" if plan[key] == "run" else "skipped"} for key in ci.JOBS}
    jobs.update({name: dict(jobs[planned]) for name, planned in ci_gate.FOLLOWERS.items()})
    jobs["changes"] = {"result": "success", "outputs": {"graph": "true" if graph else "false"}}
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
        ci_gate.check(results(ci.plan(["tests", "rust"], "One"), True), "pull_request")

    def test_unexpected_results(self, _):
        for name in [*ci.JOBS, *ci_gate.FOLLOWERS, "changes", "graph"]:
            for status in ["failure", "cancelled", "skipped", ""]:
                jobs = results(ci.FULL, True)
                jobs[name]["result"] = status
                with self.subTest(name=name, status=status), self.assertRaises(ValueError):
                    ci_gate.check(jobs, "pull_request")

    def test_selection_and_bundles_must_agree(self, _):
        with self.assertRaises(ValueError):
            ci_gate.check(results(ci.plan(["tests"]), True), "pull_request")
        with self.assertRaises(ValueError):
            ci_gate.check(results(ci.plan([], "One"), False), "pull_request")
        for event in ["push", "workflow_dispatch"]:
            with self.assertRaises(ValueError):
                ci_gate.check(results(ci.plan([]), False), event)


class BuildTests(unittest.TestCase):
    @patch.dict(os.environ, {"PATH": "/usr/bin", "HOME": "/Users/dev", "DEVELOPER_DIR": "/Developer",
                            "GITHUB_OUTPUT": "volatile", "GITHUB_RUN_ID": "123", "GH_TOKEN": "secret"}, clear=True)
    def test_manifest_inputs_are_stable(self):
        before = ci_build.swift_environment()
        os.environ.update(GITHUB_OUTPUT="other", GITHUB_RUN_ID="456")
        self.assertEqual(ci_build.swift_environment(), before)
        self.assertEqual(before, {"PATH": "/usr/bin", "HOME": "/Users/dev", "DEVELOPER_DIR": "/Developer"})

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
