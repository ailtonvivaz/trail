#!/usr/bin/env python3
"""Paired A/B benchmark runner with a quiet-host guard.

Side A is the baseline, side B the candidate. Each side is a command that prints ONE JSON
object on stdout:

    {"metrics": {"<name>": {"unit": "ms", "samples": [12.3, 11.9, ...]}}}

`samples` must be a non-empty list of finite numbers. `unit` must be the same on both sides.
When the payload has more than one metric, pick one with --metric. Anything on stderr is
ignored; a non-zero exit, a timeout, or a payload that breaks this contract invalidates the
pair (it is recorded in `interruptedSamples` and excluded from the statistics).

A "pair" is one round: side A is run once and side B is run once, in alternating balanced
order (A,B then B,A then A,B ...). The pair value of a side is the median of the samples that
single run printed. Decision (spec section 2, closed table), over the valid pairs:

    delta = median(B pair values) - median(A pair values)
    B loses a pair when its value is worse than A's (higher, or lower with --higher-is-better)

    inconclusive (exit 2): host guard failed, < --min-pairs valid pairs (default 5), or the
                           MAD of one side is > 10% of that side's median
    regression   (exit 1): B loses EVERY pair, |delta| > 2*MAD(A) and |delta| >= 3% of median(A)
    improved     (exit 0): B wins EVERY pair and passes the same two limits
    no_difference(exit 0): anything else (mixed pairs, or |delta| below either limit)

MAD is the raw median absolute deviation (no 1.4826 scaling) of the A pair values.
The decision logic lives in pure functions (`decide`, `evaluate_host_guard`, ...) so it can be
unit-tested without running anything; see test_bench_ab.py.

Examples:
    bench-ab.py --a "cmd-for-baseline" --b "cmd-for-candidate" --metric cli_help_ms --pairs 5
    bench-ab.py --aa "cmd" --rounds 10 --metric cli_help_ms     # calibration, must give 0
"""

from __future__ import annotations

import argparse
import dataclasses
import datetime as dt
import fnmatch
import json
import math
import os
import platform
import re
import shlex
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Mapping, Sequence

SCHEMA_VERSION = 1
EXIT_OK = 0
EXIT_REGRESSION = 1
EXIT_INCONCLUSIVE = 2

DEFAULT_PAIRS = 5
DEFAULT_MIN_PAIRS = 5
DEFAULT_MAD_FACTOR = 2.0
DEFAULT_MIN_RELATIVE = 0.03
DEFAULT_MAX_NOISE_RATIO = 0.10
DEFAULT_MAX_LOAD = 4.0
DEFAULT_BUSY_PERCENT = 5.0

# Build tools, the Simulator app and emulators: anything that steals CPU from the measurement.
# basename patterns (fnmatch); extend with --busy-pattern.
DEFAULT_BUSY_PATTERNS: tuple[str, ...] = (
    "swift-build",
    "swift-frontend",
    "swiftc",
    "swift-driver",
    "swift-test",
    "swift-package",
    "xcodebuild",
    "XCBBuildService",
    "SWBBuildService",
    "clang",
    "clang++",
    "cc1",
    "ld",
    "ld-prime",
    "ld64",
    "rustc",
    "cargo",
    "gradle*",
    "kotlin*",
    "Simulator",
    "qemu-system-*",
    "emulator",
    "emulator64-*",
)

PERF_ROOT = Path(__file__).resolve().parent / "verification" / "perf"
SUITE_PATTERN = re.compile(r"^[a-z0-9][a-z0-9-]*$")


class BenchABError(RuntimeError):
    pass


class PayloadContractError(BenchABError):
    pass


# ---------------------------------------------------------------------------------------
# Pure statistics over floats
# ---------------------------------------------------------------------------------------


def balanced_order(index: int) -> tuple[str, str]:
    """Pair order alternating A,B / B,A so drift hits both sides equally (A,B,B,A,A,B...)."""
    return ("A", "B") if index % 2 == 0 else ("B", "A")


def percentile_nearest_rank(values: Sequence[float], percentile: float) -> float:
    if not values:
        raise ValueError("percentile of an empty sequence")
    ordered = sorted(values)
    return ordered[max(0, math.ceil(percentile * len(ordered)) - 1)]


def median(values: Sequence[float]) -> float:
    if not values:
        raise ValueError("median of an empty sequence")
    ordered = sorted(values)
    middle = len(ordered) // 2
    if len(ordered) % 2:
        return float(ordered[middle])
    return (ordered[middle - 1] + ordered[middle]) / 2.0


def mad(values: Sequence[float]) -> float:
    """Raw median absolute deviation (not scaled to a standard deviation)."""
    center = median(values)
    return median([abs(value - center) for value in values])


def summarize(values: Sequence[float]) -> dict[str, Any]:
    if not values:
        return {"n": 0, "p50": None, "p95": None, "p99": None, "min": None, "max": None, "mad": None}
    return {
        "n": len(values),
        "p50": percentile_nearest_rank(values, 0.50),
        "p95": percentile_nearest_rank(values, 0.95),
        "p99": percentile_nearest_rank(values, 0.99),
        "min": min(values),
        "max": max(values),
        "mad": mad(values),
    }


# ---------------------------------------------------------------------------------------
# Pure host guard
# ---------------------------------------------------------------------------------------


def parse_ps_output(text: str) -> list[tuple[float, str]]:
    """Parse `ps -A -o %cpu=,comm=` into (cpu percent, command path) rows."""
    rows: list[tuple[float, str]] = []
    for line in text.splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) != 2:
            continue
        try:
            cpu = float(parts[0])
        except ValueError:
            continue
        rows.append((cpu, parts[1].strip()))
    return rows


def busy_processes(
    rows: Sequence[tuple[float, str]],
    *,
    threshold_percent: float = DEFAULT_BUSY_PERCENT,
    patterns: Sequence[str] = DEFAULT_BUSY_PATTERNS,
) -> list[dict[str, Any]]:
    """Processes above `threshold_percent` of one core whose basename matches a busy pattern."""
    found: list[dict[str, Any]] = []
    for cpu, command in rows:
        if cpu <= threshold_percent:
            continue
        name = command.rsplit("/", 1)[-1]
        if any(fnmatch.fnmatchcase(name, pattern) for pattern in patterns):
            found.append({"command": command, "cpuPercent": cpu})
    return found


def evaluate_host_guard(
    load1: float,
    *,
    max_load: float = DEFAULT_MAX_LOAD,
    busy: Sequence[Mapping[str, Any]] = (),
) -> dict[str, Any]:
    """Quiet-host guard: 1-minute load below `max_load` and no busy build/Simulator/emulator."""
    reasons: list[str] = []
    if not load1 < max_load:
        reasons.append(f"1-minute load average {load1:.2f} is not below {max_load:g}")
    for process in busy:
        reasons.append(f"{process['command']} uses {process['cpuPercent']:.1f}% of a core")
    return {"ok": not reasons, "reasons": reasons, "busy": [dict(item) for item in busy]}


# ---------------------------------------------------------------------------------------
# Pure decision logic (closed decision table)
# ---------------------------------------------------------------------------------------


@dataclasses.dataclass(frozen=True)
class PairValue:
    index: int
    a: float
    b: float


def pair_winner(a: float, b: float, higher_is_better: bool) -> str:
    if a == b:
        return "tie"
    b_is_higher = b > a
    return "B" if b_is_higher == higher_is_better else "A"


def exit_code_for(verdict: str) -> int:
    return {
        "regression": EXIT_REGRESSION,
        "improved": EXIT_OK,
        "no_difference": EXIT_OK,
        "inconclusive": EXIT_INCONCLUSIVE,
    }[verdict]


def decide(
    pairs: Sequence[PairValue],
    *,
    invalid_pairs: int = 0,
    higher_is_better: bool = False,
    min_pairs: int = DEFAULT_MIN_PAIRS,
    mad_factor: float = DEFAULT_MAD_FACTOR,
    min_relative: float = DEFAULT_MIN_RELATIVE,
    max_noise_ratio: float = DEFAULT_MAX_NOISE_RATIO,
    host_ok: bool = True,
    host_reasons: Sequence[str] = (),
) -> dict[str, Any]:
    """Return the comparison body (stats, per-pair winners, verdict, reason, exitCode)."""
    thresholds = {
        "madFactor": mad_factor,
        "minRelative": min_relative,
        "minPairs": min_pairs,
        "maxNoiseRatio": max_noise_ratio,
    }
    details = [
        {
            "index": pair.index,
            "order": list(balanced_order(pair.index)),
            "a": pair.a,
            "b": pair.b,
            "delta": pair.b - pair.a,
            "winner": pair_winner(pair.a, pair.b, higher_is_better),
        }
        for pair in pairs
    ]
    body: dict[str, Any] = {
        "higherIsBetter": higher_is_better,
        "pairs": details,
        "invalidPairs": invalid_pairs,
        "medianA": None,
        "medianB": None,
        "madA": None,
        "madB": None,
        "delta": None,
        "deltaRelative": None,
        "pairsBLost": sum(1 for item in details if item["winner"] == "A"),
        "pairsBWon": sum(1 for item in details if item["winner"] == "B"),
        "pairsTied": sum(1 for item in details if item["winner"] == "tie"),
        "thresholds": thresholds,
    }

    values_a = [pair.a for pair in pairs]
    values_b = [pair.b for pair in pairs]
    if pairs:
        median_a, median_b = median(values_a), median(values_b)
        body.update(
            medianA=median_a,
            medianB=median_b,
            madA=mad(values_a),
            madB=mad(values_b),
            delta=median_b - median_a,
            deltaRelative=(median_b - median_a) / abs(median_a) if median_a != 0 else None,
        )

    def finish(verdict: str, reason: str) -> dict[str, Any]:
        body.update(verdict=verdict, reason=reason, exitCode=exit_code_for(verdict))
        return body

    # 1) inconclusive conditions come first: they void any other reading.
    if not host_ok:
        detail = "; ".join(host_reasons) if host_reasons else "no detail"
        return finish("inconclusive", f"quiet-host guard failed: {detail}")
    if len(pairs) < min_pairs:
        return finish(
            "inconclusive",
            f"{len(pairs)} valid pair(s), at least {min_pairs} required"
            + (f" ({invalid_pairs} invalid)" if invalid_pairs else ""),
        )
    for side, side_median, side_mad in (
        ("A", body["medianA"], body["madA"]),
        ("B", body["medianB"], body["madB"]),
    ):
        if side_mad > max_noise_ratio * abs(side_median):
            return finish(
                "inconclusive",
                f"side {side} is too noisy: MAD {side_mad:.4g} > {max_noise_ratio:.0%} "
                f"of median {side_median:.4g}",
            )

    # 2) the closed table.
    delta = body["delta"]
    median_a = body["medianA"]
    mad_a = body["madA"]
    passes_mad = abs(delta) > mad_factor * mad_a
    passes_relative = abs(delta) >= min_relative * abs(median_a)
    count = len(details)
    if passes_mad and passes_relative:
        if body["pairsBLost"] == count:
            return finish(
                "regression",
                f"B lost all {count} pairs; |delta| {abs(delta):.4g} > {mad_factor:g}*MAD(A) "
                f"{mad_factor * mad_a:.4g} and >= {min_relative:.0%} of median(A)",
            )
        if body["pairsBWon"] == count:
            return finish(
                "improved",
                f"B won all {count} pairs; |delta| {abs(delta):.4g} > {mad_factor:g}*MAD(A) "
                f"{mad_factor * mad_a:.4g} and >= {min_relative:.0%} of median(A)",
            )
    if not passes_mad:
        why = f"|delta| {abs(delta):.4g} <= {mad_factor:g}*MAD(A) {mad_factor * mad_a:.4g}"
    elif not passes_relative:
        why = f"|delta| {abs(delta):.4g} < {min_relative:.0%} of median(A) {abs(median_a):.4g}"
    else:
        why = (
            f"mixed pairs (B lost {body['pairsBLost']}, won {body['pairsBWon']}, "
            f"tied {body['pairsTied']} of {count})"
        )
    return finish("no_difference", why)


# ---------------------------------------------------------------------------------------
# Pure payload handling
# ---------------------------------------------------------------------------------------


def parse_payload(stdout: str) -> dict[str, Any]:
    """The whole stdout is one JSON object; tolerate leading log lines (use the last JSON line)."""
    text = stdout.strip()
    if not text:
        raise PayloadContractError("command printed nothing on stdout")
    candidates = [text] + [line for line in reversed(text.splitlines()) if line.lstrip().startswith("{")]
    for candidate in candidates:
        try:
            value = json.loads(candidate)
        except json.JSONDecodeError:
            continue
        if isinstance(value, dict):
            return value
    raise PayloadContractError("stdout is not a JSON object")


def extract_metric(payload: Mapping[str, Any], metric: str | None) -> tuple[str, str, list[float]]:
    """Return (metric name, unit, samples) or raise PayloadContractError."""
    metrics = payload.get("metrics")
    if not isinstance(metrics, dict) or not metrics:
        raise PayloadContractError('payload has no non-empty "metrics" object')
    if metric is None:
        if len(metrics) != 1:
            raise PayloadContractError(
                f"payload has {len(metrics)} metrics ({sorted(metrics)}); choose one with --metric"
            )
        metric = next(iter(metrics))
    entry = metrics.get(metric)
    if not isinstance(entry, dict):
        raise PayloadContractError(f"metric {metric!r} is missing (have {sorted(metrics)})")
    unit = entry.get("unit")
    if not isinstance(unit, str) or not unit:
        raise PayloadContractError(f"metric {metric!r} has no unit")
    samples = entry.get("samples")
    if not isinstance(samples, list) or not samples:
        raise PayloadContractError(f"metric {metric!r} has no samples")
    clean: list[float] = []
    for sample in samples:
        if isinstance(sample, bool) or not isinstance(sample, (int, float)) or not math.isfinite(sample):
            raise PayloadContractError(f"metric {metric!r} has a non-numeric sample: {sample!r}")
        clean.append(float(sample))
    return metric, unit, clean


# ---------------------------------------------------------------------------------------
# Pure result assembly
# ---------------------------------------------------------------------------------------


def make_run_id(now: dt.datetime) -> str:
    return now.astimezone(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def default_output_path(suite: str, run_id: str, root: Path = PERF_ROOT) -> Path:
    return root / suite / f"{suite}.{run_id}.json"


def build_group(side: str, temperature: str, metric: str, unit: str, samples: Sequence[float]) -> dict[str, Any]:
    return {
        "side": side,
        "temperature": temperature,
        "metrics": {
            metric: {"unit": unit, "samples": list(samples), "summary": summarize(samples)},
        },
    }


def build_comparison(
    decision: Mapping[str, Any], *, metric: str, unit: str, temperature: str, max_load: float
) -> dict[str, Any]:
    comparison = dict(decision)
    comparison["thresholds"] = {**decision["thresholds"], "maxLoad": max_load}
    comparison.update(metric=metric, unit=unit, temperature=temperature)
    return comparison


def build_result(
    *,
    run_id: str,
    suite: str,
    generated_at: str,
    mode: str,
    host: Mapping[str, Any],
    sides: Mapping[str, Any],
    configuration: Mapping[str, Any],
    groups: Sequence[Mapping[str, Any]],
    interrupted: Sequence[Mapping[str, Any]] = (),
    comparison: Mapping[str, Any] | None = None,
    calibration: Mapping[str, Any] | None = None,
    device: Mapping[str, Any] | None = None,
    item_ids: Sequence[str] = (),
    notes: Sequence[str] = (),
    errors: Sequence[str] = (),
    status: str = "complete",
) -> dict[str, Any]:
    result: dict[str, Any] = {
        "schemaVersion": SCHEMA_VERSION,
        "runId": run_id,
        "suite": suite,
        "generatedAt": generated_at,
        "mode": mode,
        "status": status,
        "host": dict(host),
        "sides": {key: dict(value) for key, value in sides.items()},
        "configuration": dict(configuration),
        "groups": [dict(group) for group in groups],
        "errors": list(errors),
    }
    if item_ids:
        result["itemIds"] = list(item_ids)
    if device:
        result["device"] = dict(device)
    if interrupted:
        result["interruptedSamples"] = [dict(item) for item in interrupted]
    if comparison is not None:
        result["comparison"] = dict(comparison)
    if calibration is not None:
        result["calibration"] = dict(calibration)
    if notes:
        result["notes"] = list(notes)
    return result


def write_result_exclusive(path: Path, result: Mapping[str, Any]) -> None:
    """Write the result JSON; raises FileExistsError instead of overwriting an existing file."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "x", encoding="utf-8") as handle:  # "x": fail if it exists
        json.dump(result, handle, indent=2, sort_keys=True)
        handle.write("\n")


# ---------------------------------------------------------------------------------------
# I/O: host probing and command execution
# ---------------------------------------------------------------------------------------


def sysctl_value(name: str) -> str | None:
    try:
        completed = subprocess.run(
            ["sysctl", "-n", name], capture_output=True, text=True, timeout=5, check=False
        )
    except (OSError, subprocess.SubprocessError):
        return None
    return completed.stdout.strip() or None


def host_snapshot() -> dict[str, Any]:
    m1, m5, m15 = os.getloadavg()
    return {
        "model": sysctl_value("hw.model"),
        "macOS": platform.mac_ver()[0] or None,
        "arch": platform.machine(),
        "loadAverage": {"m1": m1, "m5": m5, "m15": m15},
    }


def list_cpu_rows() -> list[tuple[float, str]]:
    completed = subprocess.run(
        ["ps", "-A", "-o", "%cpu=,comm="], capture_output=True, text=True, timeout=10, check=False
    )
    return parse_ps_output(completed.stdout)


class HostGuard:
    """Stateful wrapper that runs the guard repeatedly and keeps the aggregate outcome."""

    def __init__(
        self,
        *,
        enabled: bool,
        max_load: float,
        busy_percent: float,
        patterns: Sequence[str],
    ) -> None:
        self.enabled = enabled
        self.max_load = max_load
        self.busy_percent = busy_percent
        self.patterns = tuple(patterns)
        self.checks = 0
        self.failed = False
        self.reasons: list[str] = []
        self.busy: list[dict[str, Any]] = []

    def check(self) -> tuple[bool, list[str]]:
        if not self.enabled:
            return True, []
        self.checks += 1
        load1 = os.getloadavg()[0]
        busy = busy_processes(
            list_cpu_rows(), threshold_percent=self.busy_percent, patterns=self.patterns
        )
        verdict = evaluate_host_guard(load1, max_load=self.max_load, busy=busy)
        if not verdict["ok"]:
            self.failed = True
            self.reasons.extend(verdict["reasons"])
            self.busy.extend(verdict["busy"])
        return verdict["ok"], verdict["reasons"]

    def summary(self) -> dict[str, Any]:
        if not self.enabled:
            outcome = "skipped"
        else:
            outcome = "fail" if self.failed else "pass"
        return {
            "enabled": self.enabled,
            "outcome": outcome,
            "maxLoad": self.max_load,
            "busyThresholdPercent": self.busy_percent,
            "reasons": list(self.reasons),
            "busyProcesses": list(self.busy),
            "checks": self.checks,
        }


def run_command(argv: Sequence[str], timeout: float) -> tuple[int, str, str]:
    completed = subprocess.run(
        list(argv), capture_output=True, text=True, encoding="utf-8", timeout=timeout, check=False
    )
    return completed.returncode, completed.stdout, completed.stderr


@dataclasses.dataclass
class RoundOutcome:
    pairs: list[PairValue]
    samples: dict[str, list[float]]
    interrupted: list[dict[str, Any]]
    invalid_pairs: int
    unit: str | None
    metric: str | None
    aborted_by_guard: bool
    guard_reasons: list[str]


def execute_round(
    *,
    argv_a: Sequence[str],
    argv_b: Sequence[str],
    pairs: int,
    metric: str | None,
    timeout: float,
    guard: HostGuard,
    between: Sequence[str] | None,
    warmup_runs: int,
    log=lambda message: None,
) -> RoundOutcome:
    """Run `pairs` alternating-order pairs; side-effects only here, decisions elsewhere."""
    argv_for = {"A": list(argv_a), "B": list(argv_b)}
    outcome = RoundOutcome([], {"A": [], "B": []}, [], 0, None, metric, False, [])

    for side in ("A", "B"):
        for _ in range(warmup_runs):
            run_command(argv_for[side], timeout)  # discarded, errors ignored on purpose

    previous_ran = False
    for index in range(pairs):
        ok, reasons = guard.check()
        if not ok:
            outcome.aborted_by_guard = True
            outcome.guard_reasons = reasons
            log(f"pair {index}: host guard failed: {'; '.join(reasons)}")
            break
        values: dict[str, tuple[str, str, list[float]]] = {}
        failure: tuple[str, str] | None = None
        for side in balanced_order(index):
            if previous_ran and between:
                code, _, err = run_command(between, timeout)
                if code != 0:
                    failure = (side, f"--between hook exited {code}: {err.strip()[:200]}")
                    break
            previous_ran = True
            try:
                code, stdout, stderr = run_command(argv_for[side], timeout)
            except subprocess.TimeoutExpired:
                failure = (side, f"timed out after {timeout:g}s")
                continue
            if code != 0:
                failure = (side, f"exited {code}: {stderr.strip()[:200]}")
                continue
            try:
                values[side] = extract_metric(parse_payload(stdout), outcome.metric)
            except PayloadContractError as error:
                failure = (side, str(error))
        if failure is None and values["A"][1] != values["B"][1]:
            failure = ("B", f"unit mismatch: A {values['A'][1]!r} vs B {values['B'][1]!r}")
        if failure is not None:
            outcome.invalid_pairs += 1
            outcome.interrupted.append({"side": failure[0], "index": index, "reason": failure[1]})
            log(f"pair {index}: invalid ({failure[0]}: {failure[1]})")
            continue
        name, unit, _ = values["A"]
        outcome.metric, outcome.unit = name, unit
        for side in ("A", "B"):
            outcome.samples[side].extend(values[side][2])
        pair = PairValue(index, median(values["A"][2]), median(values["B"][2]))
        outcome.pairs.append(pair)
        log(f"pair {index} ({','.join(balanced_order(index))}): A={pair.a:.4g} B={pair.b:.4g} {unit}")
    return outcome


def decide_round(outcome: RoundOutcome, args: argparse.Namespace) -> dict[str, Any]:
    decision = decide(
        outcome.pairs,
        invalid_pairs=outcome.invalid_pairs,
        higher_is_better=args.higher_is_better,
        min_pairs=DEFAULT_MIN_PAIRS,
        mad_factor=args.mad_factor,
        min_relative=args.min_relative,
        max_noise_ratio=args.max_noise_ratio,
        host_ok=not outcome.aborted_by_guard,
        host_reasons=outcome.guard_reasons,
    )
    return build_comparison(
        decision,
        metric=outcome.metric or (args.metric or "unknown"),
        unit=outcome.unit or "ms",
        temperature=args.temperature,
        max_load=args.max_load,
    )


# ---------------------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------------------


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Paired A/B benchmark runner. Exit: 0 improved/no_difference, 1 regression, "
        "2 inconclusive.",
        epilog=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("--a", dest="cmd_a", help="baseline command (prints the metrics JSON)")
    parser.add_argument("--b", dest="cmd_b", help="candidate command (prints the metrics JSON)")
    parser.add_argument(
        "--aa", metavar="CMD", help="calibration: same command on both sides, --rounds rounds"
    )
    parser.add_argument("--rounds", type=int, default=10, help="A/A rounds (default 10)")
    parser.add_argument("--metric", help="metric name to compare (needed if the payload has several)")
    parser.add_argument("--pairs", type=int, default=DEFAULT_PAIRS, help="pairs per comparison (default 5)")
    parser.add_argument("--warmup-runs", type=int, default=0, help="unrecorded runs per side first")
    parser.add_argument("--higher-is-better", action="store_true", help="metric where higher wins")
    parser.add_argument("--temperature", choices=("warm", "cold"), default="warm")
    parser.add_argument("--between", metavar="CMD", help="command run between consecutive side runs")
    parser.add_argument("--timeout", type=float, default=300.0, help="per-command timeout, seconds")
    parser.add_argument("--mad-factor", type=float, default=DEFAULT_MAD_FACTOR)
    parser.add_argument("--min-relative", type=float, default=DEFAULT_MIN_RELATIVE)
    parser.add_argument("--max-noise-ratio", type=float, default=DEFAULT_MAX_NOISE_RATIO)
    parser.add_argument("--max-load", type=float, default=DEFAULT_MAX_LOAD)
    parser.add_argument("--busy-percent", type=float, default=DEFAULT_BUSY_PERCENT)
    parser.add_argument(
        "--busy-pattern", action="append", default=[], help="extra process basename (fnmatch)"
    )
    parser.add_argument(
        "--no-host-guard",
        action="store_true",
        help="skip the quiet-host guard (recorded in the result as skipped)",
    )
    parser.add_argument("--suite", default="bench-ab", help="suite name used in the result and path")
    parser.add_argument("--item-id", action="append", default=[], help="id of the item this result measures, e.g. cli-e2e-overhead")
    parser.add_argument("--out", help="result JSON path (never overwritten); default under scripts/verification/perf")
    for side in ("a", "b"):
        parser.add_argument(f"--{side}-commit")
        parser.add_argument(f"--{side}-binary")
        parser.add_argument(f"--{side}-lc-uuid")
        parser.add_argument(f"--{side}-label")
    parser.add_argument("--device-platform", choices=("ios", "android"))
    parser.add_argument("--device-model")
    parser.add_argument("--device-os")
    parser.add_argument("--device-id")
    return parser


def validate_args(parser: argparse.ArgumentParser, args: argparse.Namespace) -> None:
    if args.aa:
        if args.cmd_a or args.cmd_b:
            parser.error("--aa cannot be combined with --a/--b")
    elif not (args.cmd_a and args.cmd_b):
        parser.error("give --a and --b, or --aa CMD")
    if not SUITE_PATTERN.match(args.suite):
        parser.error("--suite must match [a-z0-9][a-z0-9-]*")
    if args.pairs < 1 or args.rounds < 1 or args.warmup_runs < 0:
        parser.error("--pairs and --rounds must be >= 1, --warmup-runs >= 0")


def side_identity(args: argparse.Namespace, side: str, command: str) -> dict[str, Any]:
    prefix = side.lower()
    return {
        "label": getattr(args, f"{prefix}_label") or ("baseline" if side == "A" else "candidate"),
        "commit": getattr(args, f"{prefix}_commit"),
        "binaryPath": getattr(args, f"{prefix}_binary"),
        "lcUuid": getattr(args, f"{prefix}_lc_uuid"),
        "command": command,
    }


def device_identity(args: argparse.Namespace) -> dict[str, Any] | None:
    if not (args.device_platform and args.device_model and args.device_os):
        return None
    device = {"platform": args.device_platform, "model": args.device_model, "os": args.device_os}
    if args.device_id:
        device["id"] = args.device_id
    return device


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    validate_args(parser, args)

    now = dt.datetime.now(dt.timezone.utc)
    run_id = make_run_id(now)
    out_path = Path(args.out) if args.out else default_output_path(args.suite, run_id)
    if out_path.exists():
        print(f"error: refusing to overwrite existing result {out_path}", file=sys.stderr)
        return EXIT_INCONCLUSIVE

    command_a = args.aa or args.cmd_a
    command_b = args.aa or args.cmd_b
    argv_a, argv_b = shlex.split(command_a), shlex.split(command_b)
    between = shlex.split(args.between) if args.between else None

    guard = HostGuard(
        enabled=not args.no_host_guard,
        max_load=args.max_load,
        busy_percent=args.busy_percent,
        patterns=(*DEFAULT_BUSY_PATTERNS, *args.busy_pattern),
    )
    host = host_snapshot()

    def log(message: str) -> None:
        print(message, file=sys.stderr)

    all_samples: dict[str, list[float]] = {"A": [], "B": []}
    interrupted: list[dict[str, Any]] = []
    comparisons: list[dict[str, Any]] = []
    metric_name, unit = args.metric, "ms"
    rounds = args.rounds if args.aa else 1
    for round_index in range(rounds):
        if args.aa:
            log(f"A/A round {round_index + 1}/{rounds}")
        outcome = execute_round(
            argv_a=argv_a,
            argv_b=argv_b,
            pairs=args.pairs,
            metric=metric_name,
            timeout=args.timeout,
            guard=guard,
            between=between,
            warmup_runs=args.warmup_runs if round_index == 0 else 0,
            log=log,
        )
        metric_name = outcome.metric or metric_name
        unit = outcome.unit or unit
        for side in ("A", "B"):
            all_samples[side].extend(outcome.samples[side])
        interrupted.extend(
            {**item, "reason": f"round {round_index}: {item['reason']}"} if args.aa else item
            for item in outcome.interrupted
        )
        comparisons.append(decide_round(outcome, args))
        if outcome.aborted_by_guard:
            break

    host_block = {**host, "guard": guard.summary()}
    groups = [
        build_group(side, args.temperature, metric_name or "unknown", unit, all_samples[side])
        for side in ("A", "B")
    ]
    notes = []
    if args.no_host_guard:
        notes.append("Quiet-host guard skipped (--no-host-guard): verdict is not backed by a quiet host.")
    common = dict(
        run_id=run_id,
        suite=args.suite,
        generated_at=now.isoformat(),
        host=host_block,
        sides={"A": side_identity(args, "A", command_a), "B": side_identity(args, "B", command_b)},
        configuration={
            "pairs": args.pairs,
            "warmups": args.warmup_runs,
            "metric": metric_name or "unknown",
            "temperature": args.temperature,
            "higherIsBetter": args.higher_is_better,
            **({"rounds": rounds} if args.aa else {}),
        },
        groups=groups,
        interrupted=interrupted,
        device=device_identity(args),
        item_ids=args.item_id,
        notes=notes,
    )

    if args.aa:
        not_equal = sum(1 for item in comparisons if item["verdict"] != "no_difference")
        calibration = {
            "rounds": len(comparisons),
            "notNoDifference": not_equal,
            "passed": not_equal == 0 and len(comparisons) == rounds,
            "comparisons": comparisons,
        }
        result = build_result(mode="aa", calibration=calibration, **common)
        exit_code = EXIT_OK if calibration["passed"] else EXIT_REGRESSION
        summary = (
            f"A/A: {not_equal} of {len(comparisons)} round(s) were not no_difference "
            f"(requested {rounds}) -> {'PASS' if calibration['passed'] else 'FAIL, revise thresholds/guard'}"
        )
    else:
        comparison = comparisons[0]
        result = build_result(mode="ab", comparison=comparison, **common)
        exit_code = comparison["exitCode"]
        delta_pct = comparison["deltaRelative"]
        summary = (
            f"{comparison['verdict']}: {comparison['reason']}"
            + (f" (delta {delta_pct:+.1%})" if delta_pct is not None else "")
        )

    try:
        write_result_exclusive(out_path, result)
    except FileExistsError:
        print(f"error: refusing to overwrite existing result {out_path}", file=sys.stderr)
        return EXIT_INCONCLUSIVE
    print(summary)
    print(f"result: {out_path}")
    return exit_code


if __name__ == "__main__":
    sys.exit(main())
