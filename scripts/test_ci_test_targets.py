"""Run with python3 scripts/test_ci_test_targets.py. No Swift build is required."""

import io
import os
from pathlib import Path
import signal
import sys
import tempfile
import threading
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ci_test_targets as ci


class TargetTests(unittest.TestCase):
    def test_invalid_selections_do_not_run(self):
        for selection in [[""], ["One One"], ["../One"], ["One", "--command-tests"]]:
            with self.subTest(selection=selection), redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                ci.main(["--bin-path", ".", "--targets", *selection])

    def test_missing_bundle_fails(self):
        with tempfile.TemporaryDirectory() as directory, redirect_stdout(io.StringIO()):
            self.assertEqual(ci.main(["--bin-path", directory, "--targets", "Missing"]), 1)

    def test_two_bundles_overlap_then_daemon_runs_alone_even_on_failure(self):
        barrier = threading.Barrier(2, timeout=5)
        finished = []

        def run(target):
            if target == ci.DAEMON:
                self.assertCountEqual(finished, ["One", "Two"])
            else:
                barrier.wait()
            finished.append(target)
            return int(target == "Two"), f"log for {target}"

        with redirect_stdout(io.StringIO()) as output:
            self.assertEqual(ci.run_targets([ci.DAEMON, "One", "Two"], run), 1)
        self.assertEqual(finished[-1], ci.DAEMON)
        self.assertIn("::error::Failed test targets: Two", output.getvalue())

    def test_homes_are_isolated_and_daemon_has_one_worker(self):
        homes = []

        def inspect(bundle, command_tests, env, deadline, log):
            home = Path(env["TRAIL_HOME"])
            self.assertTrue(home.is_dir())
            homes.append(home)
            self.assertEqual(env.get("SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH"),
                             "1" if bundle.stem == ci.DAEMON else None)
            return 0

        with tempfile.TemporaryDirectory() as directory, patch.object(ci, "run_bundle", inspect), \
                patch.dict(os.environ, {"TRAIL_HOME": "/original"}, clear=True):
            for target in [ci.DAEMON, "Other"]:
                (Path(directory) / f"{target}.xctest").mkdir()
                self.assertEqual(ci.run_target(target, Path(directory), False)[0], 0)
            self.assertEqual(os.environ["TRAIL_HOME"], "/original")
        self.assertEqual(len(set(homes)), 2)
        self.assertFalse(any(home.exists() for home in homes))


class BundleTests(unittest.TestCase):
    def run_bundle(self, xctest, testing, command_tests=False):
        results = iter([testing] if command_tests else [xctest, testing])

        def execute(command, env, deadline, log):
            status, output = next(results)
            print(output, file=log)
            return status

        with patch.object(ci, "execute", side_effect=execute) as runner:
            status = ci.run_bundle(Path("TrailCLITests.xctest"), command_tests,
                                   {"DEVELOPER_DIR": "/Xcode"}, 300, io.StringIO())
        return status, runner.call_args_list

    def test_only_the_command_suite_runs_with_the_binaries(self):
        swift = (0, "Test run with 1 test in 1 suite passed")
        suite = r"^TrailCLITests\.TrailMCPCommandTests(/|$)"
        for command_tests in [True, False]:
            with self.subTest(command_tests=command_tests):
                status, calls = self.run_bundle((0, "Executed 0 tests"), swift, command_tests)
                self.assertEqual(status, 0)
                self.assertEqual(len(calls), 1 if command_tests else 2)
                if not command_tests:
                    self.assertEqual(calls[0].args[0], ["xcrun", "xctest", "TrailCLITests.xctest"])
                    self.assertEqual(calls[0].args[1]["SWIFT_TESTING_ENABLED"], "0")
                    self.assertNotIn("SWIFT_TESTING_ENABLED", calls[-1].args[1])
                    self.assertEqual(calls[0].args[2], calls[1].args[2])
                self.assertEqual(calls[-1].args[0][1:], [
                    "--test-bundle-path", "TrailCLITests.xctest/Contents/MacOS/TrailCLITests",
                    "--filter" if command_tests else "--skip", suite,
                    "--testing-library", "swift-testing",
                ])

    def test_empty_runs_and_either_framework_failing_are_fatal(self):
        xctest = (0, "Executed 2 tests")
        swift = (0, "Test run with 12 tests in 3 suites passed")
        empty = (69, "Test run with 0 tests passed")
        for first, second, expected in [
            (xctest, swift, 0),
            (xctest, empty, 0),
            ((0, "Executed 0 tests"), empty, 69),
            (xctest, (69, "unavailable"), 69),
            ((1, "failure"), swift, 1),
            (xctest, (2, "failure"), 2),
            (xctest, (0, ""), 1),
        ]:
            with self.subTest(xctest=first, testing=second):
                self.assertEqual(self.run_bundle(first, second)[0], expected)


class WatchdogTests(unittest.TestCase):
    def test_nonzero_runner_status_is_preserved(self):
        with tempfile.TemporaryFile(mode="w+") as log:
            status = ci.execute(["/bin/sh", "-c", "exit 7"], {}, ci.time.monotonic() + 5, log)
        self.assertEqual(status, 7)

    def test_timeout_samples_and_kills_its_own_group_even_if_sample_fails(self):
        with tempfile.TemporaryFile(mode="w+") as log, patch.object(ci, "descendants", return_value=[]), \
                patch.object(ci.subprocess, "run", side_effect=OSError("no sample")) as sample, \
                patch.object(ci.os, "killpg", wraps=os.killpg) as kill:
            status = ci.execute([sys.executable, "-c", "import signal; signal.alarm(5); signal.pause()"],
                                os.environ, 0, log)
            log.seek(0)
            self.assertIn("no sample", log.read())
        self.assertEqual(status, 124)
        pid = int(sample.call_args.args[0][1])
        self.assertNotEqual(pid, os.getpgrp())
        kill.assert_called_once_with(pid, signal.SIGKILL)


if __name__ == "__main__":
    unittest.main()
