#!/usr/bin/env python3
"""Unit tests for the pure logic of bench-ab.py (no devices, no daemons, no subprocesses).

Run: python3 -m unittest scripts/test_bench_ab.py -v   (or from Scripts)
"""

from __future__ import annotations

import datetime as dt
import importlib.util
import json
import re
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
SCHEMA_PATH = HERE / "verification" / "perf" / "perf-result.schema.json"


def load_module(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, HERE / filename)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    sys.modules[name] = module  # dataclasses resolve annotations through sys.modules
    spec.loader.exec_module(module)
    return module


ab = load_module("bench_ab", "bench-ab.py")


# --- minimal JSON Schema (draft 2020-12 subset used by perf-result.schema.json) ----------


def _type_ok(value: Any, expected: str) -> bool:
    if expected == "null":
        return value is None
    if expected == "boolean":
        return isinstance(value, bool)
    if expected == "integer":
        return isinstance(value, int) and not isinstance(value, bool)
    if expected == "number":
        return isinstance(value, (int, float)) and not isinstance(value, bool)
    if expected == "string":
        return isinstance(value, str)
    if expected == "array":
        return isinstance(value, list)
    if expected == "object":
        return isinstance(value, dict)
    raise AssertionError(f"unsupported type {expected}")


def validate(value: Any, schema: dict, root: dict, path: str = "$") -> list[str]:
    """Return a list of violations (empty = valid). Supports the keywords the schema uses."""
    if "$ref" in schema:
        target: Any = root
        for part in schema["$ref"].removeprefix("#/").split("/"):
            target = target[part]
        return validate(value, target, root, path)
    errors: list[str] = []
    if "const" in schema and value != schema["const"]:
        errors.append(f"{path}: expected const {schema['const']!r}, got {value!r}")
    if "enum" in schema and value not in schema["enum"]:
        errors.append(f"{path}: {value!r} not in {schema['enum']!r}")
    if "type" in schema:
        types = schema["type"] if isinstance(schema["type"], list) else [schema["type"]]
        if not any(_type_ok(value, item) for item in types):
            errors.append(f"{path}: type {type(value).__name__} not in {types}")
            return errors
    if isinstance(value, str) and "pattern" in schema and not re.search(schema["pattern"], value):
        errors.append(f"{path}: {value!r} does not match {schema['pattern']}")
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        if "minimum" in schema and value < schema["minimum"]:
            errors.append(f"{path}: {value} < minimum {schema['minimum']}")
        if "exclusiveMinimum" in schema and value <= schema["exclusiveMinimum"]:
            errors.append(f"{path}: {value} <= exclusiveMinimum {schema['exclusiveMinimum']}")
    if isinstance(value, list):
        if "minItems" in schema and len(value) < schema["minItems"]:
            errors.append(f"{path}: fewer than {schema['minItems']} items")
        if "maxItems" in schema and len(value) > schema["maxItems"]:
            errors.append(f"{path}: more than {schema['maxItems']} items")
        if "items" in schema:
            for index, item in enumerate(value):
                errors += validate(item, schema["items"], root, f"{path}[{index}]")
    if isinstance(value, dict):
        for key in schema.get("required", []):
            if key not in value:
                errors.append(f"{path}: missing required key {key!r}")
        if "minProperties" in schema and len(value) < schema["minProperties"]:
            errors.append(f"{path}: fewer than {schema['minProperties']} properties")
        properties = schema.get("properties", {})
        for key, item in value.items():
            if "propertyNames" in schema:
                errors += validate(key, schema["propertyNames"], root, f"{path}.<key {key}>")
            if key in properties:
                errors += validate(item, properties[key], root, f"{path}.{key}")
            elif schema.get("additionalProperties") is False:
                errors.append(f"{path}: unexpected key {key!r}")
            elif isinstance(schema.get("additionalProperties"), dict):
                errors += validate(item, schema["additionalProperties"], root, f"{path}.{key}")
    for sub in schema.get("allOf", []):
        condition = sub.get("if")
        if condition is not None and validate(value, condition, root, path):
            continue
        if "then" in sub:
            errors += validate(value, sub["then"], root, path)
    return errors


def load_schema() -> dict:
    return json.loads(SCHEMA_PATH.read_text(encoding="utf-8"))


def pairs_from(a_values, b_values) -> list:
    return [ab.PairValue(index, a, b) for index, (a, b) in enumerate(zip(a_values, b_values))]


# Stable baseline ~100 ms with a small MAD (~1); 5 pairs.
A_STABLE = [100.0, 101.0, 99.0, 100.5, 99.5]


class HelperTests(unittest.TestCase):
    def test_percentile_nearest_rank(self):
        values = list(range(1, 101))
        self.assertEqual(ab.percentile_nearest_rank(values, 0.50), 50)
        self.assertEqual(ab.percentile_nearest_rank(values, 0.95), 95)
        self.assertEqual(ab.percentile_nearest_rank(values, 0.99), 99)
        self.assertEqual(ab.percentile_nearest_rank([7.0], 0.99), 7.0)
        self.assertEqual(ab.percentile_nearest_rank([3, 1, 2], 0.5), 2)
        with self.assertRaises(ValueError):
            ab.percentile_nearest_rank([], 0.5)

    def test_median_and_mad(self):
        self.assertEqual(ab.median([3, 1, 2]), 2)
        self.assertEqual(ab.median([1, 2, 3, 4]), 2.5)
        # |x-3| = [2,1,0,1,2] -> median 1
        self.assertEqual(ab.mad([1, 2, 3, 4, 5]), 1)
        self.assertEqual(ab.mad([5, 5, 5]), 0)

    def test_summarize(self):
        summary = ab.summarize([10, 20, 30, 40, 50])
        self.assertEqual(summary["n"], 5)
        self.assertEqual(summary["p50"], 30)
        self.assertEqual(summary["min"], 10)
        self.assertEqual(summary["max"], 50)
        self.assertEqual(summary["mad"], 10)
        self.assertEqual(ab.summarize([])["n"], 0)

    def test_balanced_order(self):
        sequence = [side for index in range(4) for side in ab.balanced_order(index)]
        self.assertEqual(sequence, ["A", "B", "B", "A", "A", "B", "B", "A"])
        for first in range(0, 10, 2):
            self.assertEqual(ab.balanced_order(first), ("A", "B"))
            self.assertEqual(ab.balanced_order(first + 1), ("B", "A"))

    def test_parse_ps_and_busy_processes(self):
        text = (
            "  0.0 /sbin/launchd\n"
            " 42.5 /Applications/Xcode.app/Contents/Developer/usr/bin/swift-frontend\n"
            "  3.0 /usr/bin/clang\n"
            " 12.0 /System/Applications/Simulator.app/Contents/MacOS/Simulator\n"
            " 80.0 /usr/bin/some-unrelated-tool\n"
            " 20.0 /Users/x/Library/Android/sdk/emulator/qemu-system-aarch64\n"
            "garbage line\n"
        )
        rows = ab.parse_ps_output(text)
        self.assertEqual(len(rows), 6)
        busy = ab.busy_processes(rows)
        names = sorted(item["command"].rsplit("/", 1)[-1] for item in busy)
        self.assertEqual(names, ["Simulator", "qemu-system-aarch64", "swift-frontend"])
        # custom threshold and pattern
        busy = ab.busy_processes(rows, threshold_percent=1.0, patterns=["clang"])
        self.assertEqual([item["cpuPercent"] for item in busy], [3.0])

    def test_host_guard(self):
        self.assertTrue(ab.evaluate_host_guard(1.2)["ok"])
        self.assertFalse(ab.evaluate_host_guard(4.0)["ok"])  # strictly below 4
        self.assertTrue(ab.evaluate_host_guard(3.99)["ok"])
        self.assertTrue(ab.evaluate_host_guard(6.0, max_load=8.0)["ok"])
        busy = [{"command": "/usr/bin/swift-build", "cpuPercent": 90.0}]
        verdict = ab.evaluate_host_guard(0.5, busy=busy)
        self.assertFalse(verdict["ok"])
        self.assertIn("swift-build", verdict["reasons"][0])


class DecisionTests(unittest.TestCase):
    def test_all_pairs_lose_above_thresholds_is_regression(self):
        b = [value * 1.20 for value in A_STABLE]  # +20% on every pair
        decision = ab.decide(pairs_from(A_STABLE, b))
        self.assertEqual(decision["verdict"], "regression")
        self.assertEqual(decision["exitCode"], 1)
        self.assertEqual(decision["pairsBLost"], 5)

    def test_all_pairs_win_above_thresholds_is_improved(self):
        b = [value * 0.80 for value in A_STABLE]
        decision = ab.decide(pairs_from(A_STABLE, b))
        self.assertEqual(decision["verdict"], "improved")
        self.assertEqual(decision["exitCode"], 0)
        self.assertEqual(decision["pairsBWon"], 5)

    def test_mixed_pairs_are_no_difference(self):
        b = [101.0, 99.0, 100.0, 101.5, 98.5]  # some lose, some win
        decision = ab.decide(pairs_from(A_STABLE, b))
        self.assertEqual(decision["verdict"], "no_difference")
        self.assertEqual(decision["exitCode"], 0)

    def test_mixed_pairs_with_large_delta_still_no_difference(self):
        # B is far slower on average but wins one pair: the table needs ALL pairs to lose.
        a = [100.0, 101.0, 99.0, 100.5, 99.5]
        b = [130.0, 131.0, 98.0, 130.5, 129.5]
        decision = ab.decide(pairs_from(a, b))
        self.assertEqual(decision["verdict"], "no_difference")
        self.assertEqual(decision["pairsBWon"], 1)

    def test_below_mad_threshold_is_no_difference(self):
        # A is noisy (MAD 4 on median 100, 4% < 10%): all B pairs lose by 5-6 ms, but
        # |delta| = 6 <= 2*MAD = 8, while 6% clears the 3% limit.
        a = [100.0, 104.0, 96.0, 108.0, 92.0]
        b = [value + 6.0 for value in a]
        decision = ab.decide(pairs_from(a, b))
        self.assertEqual(decision["pairsBLost"], 5)
        self.assertLessEqual(abs(decision["delta"]), 2 * decision["madA"])
        self.assertGreaterEqual(abs(decision["delta"]), 0.03 * decision["medianA"])
        self.assertEqual(decision["verdict"], "no_difference")
        self.assertIn("MAD", decision["reason"])

    def test_below_three_percent_is_no_difference(self):
        a = [100.0, 100.0, 100.0, 100.0, 100.0]  # MAD 0: only the 3% limit can hold it back
        b = [102.0] * 5  # all lose by 2%
        decision = ab.decide(pairs_from(a, b))
        self.assertEqual(decision["pairsBLost"], 5)
        self.assertEqual(decision["verdict"], "no_difference")
        self.assertIn("3%", decision["reason"])
        # exactly 3% passes (>=)
        decision = ab.decide(pairs_from(a, [103.0] * 5))
        self.assertEqual(decision["verdict"], "regression")

    def test_fewer_than_five_pairs_is_inconclusive(self):
        b = [value * 1.5 for value in A_STABLE[:4]]
        decision = ab.decide(pairs_from(A_STABLE[:4], b))
        self.assertEqual(decision["verdict"], "inconclusive")
        self.assertEqual(decision["exitCode"], 2)
        self.assertIn("4 valid pair", decision["reason"])

    def test_invalid_pairs_reduce_the_valid_count(self):
        b = [value * 1.5 for value in A_STABLE[:4]]
        decision = ab.decide(pairs_from(A_STABLE[:4], b), invalid_pairs=1)
        self.assertEqual(decision["verdict"], "inconclusive")
        self.assertIn("1 invalid", decision["reason"])

    def test_noisy_side_is_inconclusive(self):
        noisy = [100.0, 130.0, 70.0, 150.0, 50.0]  # MAD 30 on median 100 -> 30% > 10%
        for a, b in ((noisy, [value * 2 for value in noisy]), (A_STABLE, noisy)):
            decision = ab.decide(pairs_from(a, b))
            self.assertEqual(decision["verdict"], "inconclusive")
            self.assertEqual(decision["exitCode"], 2)
            self.assertIn("noisy", decision["reason"])

    def test_noise_exactly_ten_percent_is_not_noisy(self):
        a = [90.0, 90.0, 100.0, 110.0, 110.0]  # |x-100| = [10,10,0,10,10] -> MAD 10 = 10%
        decision = ab.decide(pairs_from(a, a))
        self.assertNotEqual(decision["verdict"], "inconclusive")

    def test_host_guard_failure_is_inconclusive_even_with_clear_regression(self):
        b = [value * 1.5 for value in A_STABLE]
        decision = ab.decide(
            pairs_from(A_STABLE, b), host_ok=False, host_reasons=["load 9.00 is not below 4"]
        )
        self.assertEqual(decision["verdict"], "inconclusive")
        self.assertEqual(decision["exitCode"], 2)
        self.assertIn("load 9.00", decision["reason"])

    def test_aa_identical_distributions_is_no_difference(self):
        decision = ab.decide(pairs_from(A_STABLE, list(A_STABLE)))
        self.assertEqual(decision["verdict"], "no_difference")
        self.assertEqual(decision["exitCode"], 0)
        self.assertEqual(decision["pairsTied"], 5)
        # same values, different arrangement: still mixed/no_difference
        shuffled = [99.5, 100.5, 99.0, 101.0, 100.0]
        self.assertEqual(ab.decide(pairs_from(A_STABLE, shuffled))["verdict"], "no_difference")

    def test_higher_is_better_inverts_winner(self):
        higher = [value * 1.20 for value in A_STABLE]
        up = ab.decide(pairs_from(A_STABLE, higher), higher_is_better=True)
        self.assertEqual(up["verdict"], "improved")
        self.assertEqual(up["exitCode"], 0)
        down = ab.decide(pairs_from(A_STABLE, [v * 0.8 for v in A_STABLE]), higher_is_better=True)
        self.assertEqual(down["verdict"], "regression")
        self.assertEqual(down["exitCode"], 1)
        # default (lower is better) reads the same data the other way round
        self.assertEqual(ab.decide(pairs_from(A_STABLE, higher))["verdict"], "regression")

    def test_zero_median_edge_cases(self):
        zeros = [0.0] * 5
        decision = ab.decide(pairs_from(zeros, zeros))
        self.assertEqual(decision["verdict"], "no_difference")
        self.assertIsNone(decision["deltaRelative"])

    def test_exit_codes(self):
        self.assertEqual(ab.exit_code_for("regression"), 1)
        self.assertEqual(ab.exit_code_for("improved"), 0)
        self.assertEqual(ab.exit_code_for("no_difference"), 0)
        self.assertEqual(ab.exit_code_for("inconclusive"), 2)

    def test_custom_thresholds(self):
        b = [value * 1.02 for value in A_STABLE]  # +2%: below 3% default, above 1%
        self.assertEqual(ab.decide(pairs_from(A_STABLE, b))["verdict"], "no_difference")
        strict = ab.decide(pairs_from(A_STABLE, b), min_relative=0.01)
        self.assertEqual(strict["verdict"], "regression")


class PayloadTests(unittest.TestCase):
    def test_extract_metric_contract(self):
        payload = {"metrics": {"x_ms": {"unit": "ms", "samples": [1, 2.5]}}}
        self.assertEqual(ab.extract_metric(payload, None), ("x_ms", "ms", [1.0, 2.5]))
        self.assertEqual(ab.extract_metric(payload, "x_ms")[0], "x_ms")

    def test_extract_metric_rejects_bad_payloads(self):
        bad_payloads = [
            {},
            {"metrics": {}},
            {"metrics": {"x": {"unit": "ms", "samples": []}}},
            {"metrics": {"x": {"samples": [1]}}},
            {"metrics": {"x": {"unit": "ms", "samples": ["1"]}}},
            {"metrics": {"x": {"unit": "ms", "samples": [True]}}},
            {"metrics": {"x": {"unit": "ms", "samples": [float("nan")]}}},
        ]
        for payload in bad_payloads:
            with self.assertRaises(ab.PayloadContractError, msg=str(payload)):
                ab.extract_metric(payload, None)
        two = {"metrics": {"a": {"unit": "ms", "samples": [1]}, "b": {"unit": "ms", "samples": [1]}}}
        with self.assertRaises(ab.PayloadContractError):
            ab.extract_metric(two, None)  # ambiguous without --metric
        with self.assertRaises(ab.PayloadContractError):
            ab.extract_metric(two, "c")

    def test_parse_payload(self):
        line = '{"metrics": {"x": {"unit": "ms", "samples": [1]}}}'
        self.assertIn("metrics", ab.parse_payload(line + "\n"))
        self.assertIn("metrics", ab.parse_payload("log noise\n" + line + "\n"))
        for text in ("", "not json", "[1, 2]"):
            with self.assertRaises(ab.PayloadContractError):
                ab.parse_payload(text)


class ResultTests(unittest.TestCase):
    @staticmethod
    def sample_result(mode: str = "ab", *, guard_enabled: bool = True) -> dict:
        b = [value * 1.2 for value in A_STABLE]
        decision = ab.decide(pairs_from(A_STABLE, b))
        comparison = ab.build_comparison(
            decision, metric="cli_help_ms", unit="ms", temperature="warm", max_load=4.0
        )
        guard = ab.HostGuard(enabled=guard_enabled, max_load=4.0, busy_percent=5.0, patterns=())
        side = lambda command: {  # noqa: E731
            "label": "x",
            "commit": "abc1234",
            "binaryPath": "/x/trail",
            "lcUuid": None,
            "command": command,
        }
        now = dt.datetime(2026, 11, 19, 12, 0, 0, tzinfo=dt.timezone.utc)
        kwargs: dict[str, Any] = dict(
            run_id=ab.make_run_id(now),
            suite="cli-e2e",
            generated_at=now.isoformat(),
            host={
                "model": "Mac16,6",
                "macOS": "27.2",
                "arch": "arm64",
                "loadAverage": {"m1": 1.0, "m5": 1.5, "m15": 2.0},
                "guard": guard.summary(),
            },
            sides={"A": side("a"), "B": side("b")},
            configuration={"pairs": 5, "warmups": 0, "metric": "cli_help_ms", "temperature": "warm"},
            groups=[
                ab.build_group("A", "warm", "cli_help_ms", "ms", A_STABLE),
                ab.build_group("B", "warm", "cli_help_ms", "ms", b),
            ],
            interrupted=[{"side": "A", "index": 9, "reason": "timed out"}],
            device={"platform": "ios", "model": "iPhone 17 Pro", "os": "27.2"},
            item_ids=["cold-start"],
        )
        if mode == "ab":
            return ab.build_result(mode="ab", comparison=comparison, **kwargs)
        calibration = {
            "rounds": 1,
            "notNoDifference": 1,
            "passed": False,
            "comparisons": [comparison],
        }
        return ab.build_result(mode="aa", calibration=calibration, **kwargs)

    def test_ab_result_matches_schema(self):
        result = self.sample_result("ab")
        self.assertEqual(validate(result, load_schema(), load_schema()), [])
        for key in ("schemaVersion", "runId", "suite", "generatedAt", "host", "sides", "groups", "comparison"):
            self.assertIn(key, result)
        self.assertEqual(result["comparison"]["verdict"], "regression")

    def test_aa_result_matches_schema(self):
        result = self.sample_result("aa")
        self.assertEqual(validate(result, load_schema(), load_schema()), [])

    def test_skipped_guard_is_recorded(self):
        result = self.sample_result("ab", guard_enabled=False)
        self.assertEqual(result["host"]["guard"]["outcome"], "skipped")
        self.assertFalse(result["host"]["guard"]["enabled"])
        self.assertEqual(validate(result, load_schema(), load_schema()), [])

    def test_schema_rejects_malformed_results(self):
        schema = load_schema()
        broken = self.sample_result("ab")
        del broken["host"]
        self.assertTrue(validate(broken, schema, schema))
        broken = self.sample_result("ab")
        broken["comparison"]["verdict"] = "maybe"
        self.assertTrue(validate(broken, schema, schema))
        broken = self.sample_result("ab")
        del broken["comparison"]
        self.assertTrue(validate(broken, schema, schema))  # mode ab requires comparison
        broken = self.sample_result("ab")
        broken["groups"][0]["temperature"] = "lukewarm"
        self.assertTrue(validate(broken, schema, schema))

    def test_default_output_path_and_naming(self):
        path = ab.default_output_path("cli-e2e", "20261119T120000Z", Path("/tmp/perf"))
        self.assertEqual(path, Path("/tmp/perf/cli-e2e/cli-e2e.20261119T120000Z.json"))
        self.assertRegex(ab.make_run_id(dt.datetime(2026, 11, 19, 12, 0, 0, tzinfo=dt.timezone.utc)), r"^\d{8}T\d{6}Z$")

    def test_refuses_to_overwrite_output(self):
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "nested" / "suite" / "suite.20261119T120000Z.json"
            result = self.sample_result("ab")
            ab.write_result_exclusive(target, result)
            original = target.read_text(encoding="utf-8")
            with self.assertRaises(FileExistsError):
                ab.write_result_exclusive(target, {"different": True})
            self.assertEqual(target.read_text(encoding="utf-8"), original)
            self.assertEqual(json.loads(original)["suite"], "cli-e2e")


if __name__ == "__main__":
    unittest.main()
