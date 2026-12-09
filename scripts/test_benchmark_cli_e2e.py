#!/usr/bin/env python3
"""Unit tests for the pure helpers of benchmark-cli-e2e.py (nothing is executed against a daemon).

Run: python3 -m unittest scripts/test_benchmark_cli_e2e.py -v
"""

from __future__ import annotations

import datetime as dt
import importlib.util
import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent


def load_module(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, HERE / filename)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


cli = load_module("benchmark_cli_e2e", "benchmark-cli-e2e.py")
ab = cli.ab
schema_tests = load_module("test_bench_ab_shared", "test_bench_ab.py")


class ArgumentTests(unittest.TestCase):
    def test_probe_argv_uses_real_cheap_commands(self):
        self.assertEqual(cli.probe_argv("/x/trail", "help"), ["/x/trail", "--help"])
        self.assertEqual(cli.probe_argv("/x/trail", "sessions"), ["/x/trail", "sessions", "--json"])
        self.assertEqual(
            cli.probe_argv("/x/trail", "daemon-start"), ["/x/trail", "daemon", "start", "--json"]
        )
        with self.assertRaises(cli.CLIBenchmarkError):
            cli.probe_argv("/x/trail", "mcp")

    def test_no_probe_forces_device_discovery(self):
        for probe in cli.CLI_PROBES:
            self.assertNotIn("devices", cli.probe_argv("/x/trail", probe))
        self.assertNotIn("devices", cli.mcp_argv("/x/trail"))
        self.assertNotEqual(cli.MCP_TOOL, "list_devices")

    def test_mcp_argv_selects_profile_that_has_the_tool(self):
        self.assertEqual(cli.mcp_argv("/x/trail"), ["/x/trail", "mcp", "--toolset", "device"])

    def test_select_probes(self):
        self.assertEqual(cli.select_probes("all"), ["help", "sessions", "daemon-start", "mcp"])
        self.assertEqual(cli.select_probes("mcp"), ["mcp"])
        with self.assertRaises(cli.CLIBenchmarkError):
            cli.select_probes("devices")

    def test_probe_environment_isolates_home(self):
        environment = cli.probe_environment({"PATH": "/bin", "TRAIL_HOME": "/owner"}, Path("/iso"))
        self.assertEqual(environment["TRAIL_HOME"], "/iso")
        self.assertEqual(environment["PATH"], "/bin")

    def test_defaults_match_the_spec(self):
        self.assertEqual(cli.DEFAULT_WARMUPS, 3)
        self.assertEqual(cli.DEFAULT_RUNS, 30)

    def test_parser_defaults_and_help(self):
        args = cli.build_parser().parse_args(["--trail", "/x/trail", "--home", "/h"])
        self.assertEqual((args.warmups, args.runs, args.probe), (3, 30, "all"))
        with self.assertRaises(SystemExit):
            cli.build_parser().parse_args([])  # --trail and --home are required


class BinaryTests(unittest.TestCase):
    def test_missing_binary_fails_clearly(self):
        with self.assertRaises(cli.CLIBenchmarkError) as context:
            cli.require_trail_binary("/definitely/not/here/trail")
        self.assertIn("does not exist", str(context.exception))

    def test_non_executable_file_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "trail"
            path.write_text("#!/bin/sh\n", encoding="utf-8")
            path.chmod(stat.S_IRUSR | stat.S_IWUSR)
            with self.assertRaises(cli.CLIBenchmarkError):
                cli.require_trail_binary(str(path))
            path.chmod(stat.S_IRWXU)
            self.assertEqual(cli.require_trail_binary(str(path)), path.resolve())

    def test_main_exits_2_when_binary_is_missing(self):
        code = cli.main(["--trail", "/definitely/not/here/trail", "--home", "/tmp/never-created-home"])
        self.assertEqual(code, 2)
        self.assertFalse(os.path.exists("/tmp/never-created-home"))


class MetricsTests(unittest.TestCase):
    SAMPLES = {"cli_sessions_ms": [10.0, 12.0, 11.0], "cli_help_ms": [5.0, 6.0]}

    def test_metrics_payload_matches_bench_ab_contract(self):
        payload = cli.metrics_payload(self.SAMPLES, "cli_sessions_ms")
        self.assertEqual(
            ab.extract_metric(payload, None), ("cli_sessions_ms", "ms", [10.0, 12.0, 11.0])
        )
        both = cli.metrics_payload(self.SAMPLES)
        self.assertEqual(sorted(both["metrics"]), ["cli_help_ms", "cli_sessions_ms"])
        self.assertEqual(ab.extract_metric(both, "cli_help_ms")[2], [5.0, 6.0])
        with self.assertRaises(ab.PayloadContractError):
            ab.extract_metric(both, None)  # ambiguous without --metric

    def test_metrics_payload_unknown_metric(self):
        with self.assertRaises(cli.CLIBenchmarkError):
            cli.metrics_payload(self.SAMPLES, "nope")

    def test_summarize_metrics(self):
        summary = cli.summarize_metrics(self.SAMPLES)["cli_sessions_ms"]["summary"]
        self.assertEqual(summary["n"], 3)
        self.assertEqual(summary["p50"], 11.0)
        self.assertEqual(summary["max"], 12.0)

    def test_ns_to_ms(self):
        self.assertEqual(cli.ns_to_ms(1_500_000), 1.5)

    def test_every_probe_declares_ms_metrics(self):
        for probe, metrics in cli.PROBE_METRICS.items():
            for name in metrics:
                self.assertTrue(name.endswith("_ms"), (probe, name))


class ResultTests(unittest.TestCase):
    def test_single_result_matches_schema(self):
        now = dt.datetime(2026, 11, 19, 12, 0, 0, tzinfo=dt.timezone.utc)
        guard = ab.HostGuard(enabled=True, max_load=4.0, busy_percent=5.0, patterns=())
        result = cli.build_single_result(
            run_id=ab.make_run_id(now),
            generated_at=now.isoformat(),
            host={
                "model": "Mac16,6",
                "macOS": "27.2",
                "arch": "arm64",
                "loadAverage": {"m1": 1.0, "m5": 1.0, "m15": 1.0},
            },
            trail="/x/trail",
            home="/iso",
            samples_by_metric={
                "cli_help_ms": [5.0, 6.0, 5.5],
                "mcp_total_ms": [30.0, 31.0, 29.0],
            },
            interrupted=[{"side": "single", "index": 2, "reason": "mcp: timed out"}],
            probes=["help", "mcp"],
            warmups=3,
            runs=30,
            guard_summary=guard.summary(),
        )
        schema = schema_tests.load_schema()
        self.assertEqual(schema_tests.validate(result, schema, schema), [])
        self.assertEqual(result["suite"], "cli-e2e")
        self.assertEqual(result["mode"], "single")
        self.assertEqual(result["groups"][0]["temperature"], "warm")
        self.assertEqual(result["itemIds"], ["cli-e2e-overhead"])


if __name__ == "__main__":
    unittest.main()
