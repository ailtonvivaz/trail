#!/usr/bin/env python3
"""CLI and MCP end-to-end overhead benchmark against a real daemon.

No device or simulator is needed: every probe is a cheap, REST-backed read or the process floor.
Probes (a probe is one fresh process per run):

    help          `trail --help`                      process floor, no daemon involved
    sessions      `trail sessions --json`             cheapest REST-backed read (no device discovery)
    daemon-start  `trail daemon start --json`         idempotent: daemon already running
    mcp           `trail mcp --toolset device`   stdio: spawn -> initialize -> tools/call
                                                      list_sessions

`trail devices` / `list_devices` are never used: they force a full device discovery.
`list_sessions` stands in for the spec's `get_screen`, which needs a device.

Metric names (all in ms): cli_help_ms, cli_sessions_ms, cli_daemon_start_ms, mcp_initialize_ms
(spawn until the initialize response), mcp_tool_call_ms (the tools/call round trip) and
mcp_total_ms (spawn until the tool response).

Outputs:
    default        a result JSON in the perf-result schema (suite "cli-e2e") under
                   scripts/verification/perf/cli-e2e/, never overwritten
    --metrics-only prints ONE line `{"metrics": {...}}` on stdout and writes no file; that is the
                   input contract of bench-ab.py (pick one probe/metric with --probe and --metric)

A daemon is started once before the probes (not timed) with TRAIL_HOME=--home and stopped
at the end unless --keep-daemon. The home must be isolated (never the owner's data directory).
Not collected yet: TCP connections / requests per command (needs the daemon debug counter or
lsof); the result records that in `notes`.

Example (A/B of two builds, one daemon per build, run in sequence):
    bench-ab.py --suite cli-e2e --metric cli_sessions_ms --pairs 5 \\
      --a "benchmark-cli-e2e.py --trail /A/trail --home /tmp/home-a --probe sessions --metrics-only" \\
      --b "benchmark-cli-e2e.py --trail /B/trail --home /tmp/home-b --probe sessions --metrics-only"
"""

from __future__ import annotations

import argparse
import datetime as dt
import importlib.util
import json
import os
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Callable, Sequence

HERE = Path(__file__).resolve().parent

SUITE = "cli-e2e"
ITEM_IDS = ["cli-e2e-overhead"]
DEFAULT_WARMUPS = 3
DEFAULT_RUNS = 30
CLI_PROBES = ("help", "sessions", "daemon-start")
ALL_PROBES = (*CLI_PROBES, "mcp")
MCP_PROTOCOL_VERSION = "2025-11-25"
MCP_TOOL = "list_sessions"
MCP_PROFILE = "device"  # list_sessions is in the `device` toolset; the default toolset is `basic`
PROBE_METRICS = {
    "help": ("cli_help_ms",),
    "sessions": ("cli_sessions_ms",),
    "daemon-start": ("cli_daemon_start_ms",),
    "mcp": ("mcp_initialize_ms", "mcp_tool_call_ms", "mcp_total_ms"),
}


def _load_bench_ab():
    """Share the statistics/result helpers with bench-ab.py (single source of truth)."""
    spec = importlib.util.spec_from_file_location("bench_ab", HERE / "bench-ab.py")
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    sys.modules.setdefault("bench_ab", module)
    spec.loader.exec_module(module)
    return module


ab = _load_bench_ab()


class CLIBenchmarkError(RuntimeError):
    pass


class MCPFailure(CLIBenchmarkError):
    pass


# ---------------------------------------------------------------------------------------
# Pure helpers (unit-tested)
# ---------------------------------------------------------------------------------------


def require_trail_binary(path_text: str) -> Path:
    """Resolve the trail binary or fail clearly (this script never builds anything)."""
    path = Path(path_text).expanduser()
    if not path.exists():
        raise CLIBenchmarkError(
            f"trail binary does not exist: {path} (build it first; this script never builds)"
        )
    if not path.is_file() or not os.access(path, os.X_OK):
        raise CLIBenchmarkError(f"trail binary is not an executable file: {path}")
    return path.resolve()


def probe_argv(trail: Path | str, probe: str) -> list[str]:
    """argv for a CLI probe. `mcp` is driven over stdio by run_mcp_once, not by this."""
    binary = str(trail)
    argv = {
        "help": [binary, "--help"],
        "sessions": [binary, "sessions", "--json"],
        "daemon-start": [binary, "daemon", "start", "--json"],
    }
    if probe not in argv:
        raise CLIBenchmarkError(f"{probe!r} is not a CLI probe (have {sorted(argv)})")
    return argv[probe]


def mcp_argv(trail: Path | str) -> list[str]:
    return [str(trail), "mcp", "--toolset", MCP_PROFILE]


def probe_environment(base: dict[str, str], home: Path) -> dict[str, str]:
    environment = dict(base)
    environment["TRAIL_HOME"] = str(home)
    return environment


def select_probes(selection: str) -> list[str]:
    if selection == "all":
        return list(ALL_PROBES)
    if selection not in ALL_PROBES:
        raise CLIBenchmarkError(f"unknown probe {selection!r}; choose from {', '.join(ALL_PROBES)}, all")
    return [selection]


def ns_to_ms(nanoseconds: int) -> float:
    return nanoseconds / 1_000_000.0


def metrics_payload(samples_by_metric: dict[str, list[float]], only: str | None = None) -> dict[str, Any]:
    """The `{"metrics": ...}` contract consumed by bench-ab.py."""
    names = [name for name in samples_by_metric if only is None or name == only]
    if only is not None and not names:
        raise CLIBenchmarkError(
            f"metric {only!r} was not produced (have {sorted(samples_by_metric)})"
        )
    return {"metrics": {name: {"unit": "ms", "samples": list(samples_by_metric[name])} for name in names}}


def summarize_metrics(samples_by_metric: dict[str, list[float]]) -> dict[str, dict[str, Any]]:
    return {
        name: {"unit": "ms", "samples": list(samples), "summary": ab.summarize(samples)}
        for name, samples in samples_by_metric.items()
    }


def build_single_result(
    *,
    run_id: str,
    generated_at: str,
    host: dict[str, Any],
    trail: Path | str,
    home: Path | str,
    samples_by_metric: dict[str, list[float]],
    interrupted: Sequence[dict[str, Any]],
    probes: Sequence[str],
    warmups: int,
    runs: int,
    guard_summary: dict[str, Any],
    commit: str | None = None,
    lc_uuid: str | None = None,
    errors: Sequence[str] = (),
) -> dict[str, Any]:
    group = {
        "side": "single",
        "temperature": "warm",
        "metrics": summarize_metrics(samples_by_metric),
    }
    return ab.build_result(
        run_id=run_id,
        suite=SUITE,
        generated_at=generated_at,
        mode="single",
        host={**host, "guard": guard_summary},
        sides={
            "single": {
                "label": "trail",
                "commit": commit,
                "binaryPath": str(trail),
                "lcUuid": lc_uuid,
                "command": f"{trail} (probes: {', '.join(probes)})",
            }
        },
        configuration={"warmups": warmups, "samples": runs, "temperature": "warm"},
        groups=[group],
        interrupted=list(interrupted),
        item_ids=ITEM_IDS,
        notes=[
            f"home={home}",
            "Connections/requests per command are not collected (needs the daemon debug counter or lsof).",
            f"MCP probe uses `trail mcp --toolset {MCP_PROFILE}` and tool {MCP_TOOL} "
            "(get_screen needs a device).",
        ],
        errors=list(errors),
        status="failed" if errors else "complete",
    )


# ---------------------------------------------------------------------------------------
# I/O
# ---------------------------------------------------------------------------------------


def time_cli_once(argv: Sequence[str], environment: dict[str, str], timeout: float) -> float:
    """One timed process run in ms; raises CLIBenchmarkError on failure or timeout."""
    start = time.perf_counter_ns()
    try:
        completed = subprocess.run(
            list(argv),
            env=environment,
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=timeout,
            check=False,
        )
    except subprocess.TimeoutExpired as error:
        raise CLIBenchmarkError(f"{' '.join(argv)} timed out after {timeout:g}s") from error
    elapsed = time.perf_counter_ns() - start
    if completed.returncode != 0:
        raise CLIBenchmarkError(
            f"{' '.join(argv)} exited {completed.returncode}: {completed.stderr.strip()[:200]}"
        )
    return ns_to_ms(elapsed)


class MCPProcess:
    """Minimal JSON-RPC stdio client adapted from mcp-tools-smoke.py (kept in sync by hand)."""

    def __init__(self, argv: Sequence[str], environment: dict[str, str]) -> None:
        self.process = subprocess.Popen(
            list(argv),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            encoding="utf-8",
            env=environment,
        )
        self.next_request_id = 1

    def _write(self, payload: dict[str, Any]) -> None:
        if self.process.stdin is None:
            raise MCPFailure("MCP stdin was unavailable")
        self.process.stdin.write(json.dumps(payload, sort_keys=True) + "\n")
        self.process.stdin.flush()

    def notify(self, method: str, params: dict[str, Any]) -> None:
        self._write({"jsonrpc": "2.0", "method": method, "params": params})

    def request(self, method: str, params: dict[str, Any]) -> dict[str, Any]:
        request_id = self.next_request_id
        self.next_request_id += 1
        self._write({"jsonrpc": "2.0", "id": request_id, "method": method, "params": params})
        if self.process.stdout is None:
            raise MCPFailure("MCP stdout was unavailable")
        line = self.process.stdout.readline()
        if not line:
            raise MCPFailure("trail mcp closed stdout early")
        try:
            response = json.loads(line)
        except json.JSONDecodeError as error:
            raise MCPFailure(f"non-JSON content on MCP stdout: {line!r}") from error
        if not isinstance(response, dict) or response.get("id") != request_id:
            raise MCPFailure(f"unexpected JSON-RPC response: {response!r}")
        if "error" in response:
            raise MCPFailure(f"MCP protocol error: {response['error']!r}")
        return response

    def close(self) -> None:
        if self.process.stdin is not None:
            try:
                self.process.stdin.close()
            except OSError:
                pass
            self.process.stdin = None
        try:
            self.process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait(timeout=2)
        if self.process.stdout is not None:
            self.process.stdout.close()


def run_mcp_once(trail: Path | str, environment: dict[str, str]) -> dict[str, float]:
    """One MCP session: returns {metric: ms} for initialize, tool call and total."""
    start = time.perf_counter_ns()
    process = MCPProcess(mcp_argv(trail), environment)
    try:
        initialized = process.request(
            "initialize",
            {
                "protocolVersion": MCP_PROTOCOL_VERSION,
                "capabilities": {},
                "clientInfo": {"name": "trail-cli-e2e-benchmark", "version": "1"},
            },
        )
        initialized_at = time.perf_counter_ns()
        if initialized.get("result", {}).get("serverInfo", {}).get("name") != "trail":
            raise MCPFailure("initialize did not identify the Trail MCP server")
        process.notify("notifications/initialized", {})
        call_start = time.perf_counter_ns()
        response = process.request("tools/call", {"name": MCP_TOOL, "arguments": {}})
        done = time.perf_counter_ns()
        result = response.get("result")
        if not isinstance(result, dict) or result.get("isError") is True:
            raise MCPFailure(f"{MCP_TOOL} failed: {result!r}")
    finally:
        process.close()
    return {
        "mcp_initialize_ms": ns_to_ms(initialized_at - start),
        "mcp_tool_call_ms": ns_to_ms(done - call_start),
        "mcp_total_ms": ns_to_ms(done - start),
    }


def collect_samples(
    *,
    trail: Path,
    environment: dict[str, str],
    probes: Sequence[str],
    warmups: int,
    runs: int,
    timeout: float,
    log: Callable[[str], None],
) -> tuple[dict[str, list[float]], list[dict[str, Any]]]:
    samples: dict[str, list[float]] = {}
    interrupted: list[dict[str, Any]] = []
    for probe in probes:
        log(f"probe {probe}: {warmups} warmup(s) + {runs} run(s)")
        for index in range(warmups + runs):
            recorded = index >= warmups
            try:
                if probe == "mcp":
                    values = run_mcp_once(trail, environment)
                else:
                    metric = PROBE_METRICS[probe][0]
                    values = {metric: time_cli_once(probe_argv(trail, probe), environment, timeout)}
            except CLIBenchmarkError as error:
                if recorded:
                    interrupted.append(
                        {"side": "single", "index": index - warmups, "reason": f"{probe}: {error}"}
                    )
                log(f"  {probe} run {index} failed: {error}")
                continue
            if recorded:
                for name, value in values.items():
                    samples.setdefault(name, []).append(value)
    return samples, interrupted


def daemon_command(trail: Path, environment: dict[str, str], action: str, timeout: float) -> None:
    completed = subprocess.run(
        [str(trail), "daemon", action, "--json"],
        env=environment,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=timeout,
        check=False,
    )
    if completed.returncode != 0:
        raise CLIBenchmarkError(
            f"trail daemon {action} exited {completed.returncode}: {completed.stderr.strip()[:200]}"
        )


# ---------------------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------------------


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="CLI/MCP end-to-end overhead benchmark. Never builds anything.",
        epilog=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("--trail", required=True, help="path to the trail binary")
    parser.add_argument("--home", required=True, help="isolated TRAIL_HOME for the daemon")
    parser.add_argument("--probe", default="all", help=f"{', '.join(ALL_PROBES)} or all (default)")
    parser.add_argument("--warmups", type=int, default=DEFAULT_WARMUPS)
    parser.add_argument("--runs", type=int, default=DEFAULT_RUNS)
    parser.add_argument("--timeout", type=float, default=60.0, help="per-run timeout, seconds")
    parser.add_argument(
        "--metrics-only",
        action="store_true",
        help='print one {"metrics": ...} line (bench-ab.py input) and write no result file',
    )
    parser.add_argument("--metric", help="with --metrics-only: emit only this metric")
    parser.add_argument("--keep-daemon", action="store_true", help="do not stop the daemon at the end")
    parser.add_argument("--commit", help="commit of the build under test (recorded)")
    parser.add_argument("--lc-uuid", help="LC_UUID of the traild binary (recorded)")
    parser.add_argument("--out", help="result path (never overwritten); default under scripts/verification/perf")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.warmups < 0 or args.runs < 1:
        parser.error("--warmups must be >= 0 and --runs >= 1")

    def log(message: str) -> None:
        print(message, file=sys.stderr)

    try:
        trail = require_trail_binary(args.trail)
        probes = select_probes(args.probe)
    except CLIBenchmarkError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2

    home = Path(args.home).expanduser().resolve()
    home.mkdir(parents=True, exist_ok=True)
    environment = probe_environment(dict(os.environ), home)

    now = dt.datetime.now(dt.timezone.utc)
    run_id = ab.make_run_id(now)
    out_path = Path(args.out) if args.out else ab.default_output_path(SUITE, run_id)
    if not args.metrics_only and out_path.exists():
        print(f"error: refusing to overwrite existing result {out_path}", file=sys.stderr)
        return 2

    guard = ab.HostGuard(
        enabled=True,
        max_load=ab.DEFAULT_MAX_LOAD,
        busy_percent=ab.DEFAULT_BUSY_PERCENT,
        patterns=ab.DEFAULT_BUSY_PATTERNS,
    )
    host = ab.host_snapshot()
    errors: list[str] = []
    guard.check()  # informative here: bench-ab.py is the one that enforces it
    try:
        if any(probe != "help" for probe in probes):
            daemon_command(trail, environment, "start", args.timeout)
        samples, interrupted = collect_samples(
            trail=trail,
            environment=environment,
            probes=probes,
            warmups=args.warmups,
            runs=args.runs,
            timeout=args.timeout,
            log=log,
        )
    except CLIBenchmarkError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2
    finally:
        if not args.keep_daemon and any(probe != "help" for probe in probes):
            try:
                daemon_command(trail, environment, "stop", args.timeout)
            except (CLIBenchmarkError, subprocess.SubprocessError) as error:
                errors.append(f"daemon stop failed: {error}")
                log(f"warning: daemon stop failed: {error}")
    guard.check()

    if not samples:
        print("error: every run failed; no samples collected", file=sys.stderr)
        return 2

    if args.metrics_only:
        try:
            print(json.dumps(metrics_payload(samples, args.metric), sort_keys=True))
        except CLIBenchmarkError as error:
            print(f"error: {error}", file=sys.stderr)
            return 2
        return 0

    result = build_single_result(
        run_id=run_id,
        generated_at=now.isoformat(),
        host=host,
        trail=trail,
        home=home,
        samples_by_metric=samples,
        interrupted=interrupted,
        probes=probes,
        warmups=args.warmups,
        runs=args.runs,
        guard_summary=guard.summary(),
        commit=args.commit,
        lc_uuid=args.lc_uuid,
        errors=errors,
    )
    try:
        ab.write_result_exclusive(out_path, result)
    except FileExistsError:
        print(f"error: refusing to overwrite existing result {out_path}", file=sys.stderr)
        return 2
    for name, entry in result["groups"][0]["metrics"].items():
        summary = entry["summary"]
        print(f"{name}: p50={summary['p50']:.2f} p95={summary['p95']:.2f} ms (n={summary['n']})")
    if interrupted:
        print(f"{len(interrupted)} run(s) failed and were excluded", file=sys.stderr)
    print(f"result: {out_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
