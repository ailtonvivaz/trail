#!/usr/bin/env python3
"""Run prebuilt macOS test bundles in isolation, with one deadline per target."""

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
from contextlib import suppress
import os
from pathlib import Path
import re
import signal
import subprocess
import tempfile
import time


DAEMON = "TrailDaemonTests"
CLI = "TrailCLITests"
COMMAND_SUITE = CLI + ".TrailMCPCommandTests"
LIMIT = 300


def descendants(pid, log):
    # Foundation subprocesses can create process groups of their own.
    try:
        table = subprocess.check_output(["ps", "-axo", "pid=,ppid="], timeout=5, text=True)
        children = {}
        for line in table.splitlines():
            child, parent = map(int, line.split())
            children.setdefault(parent, []).append(child)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"Could not enumerate child processes: {error}", file=log)
        return []
    tree = [pid]
    for parent in tree:
        tree.extend(children.get(parent, []))
    return tree[1:]


def stop_hung_runner(process, log):
    try:
        for pid in [process.pid, *descendants(process.pid, log)]:
            print(f"Sampling process {pid}", file=log, flush=True)
            try:
                subprocess.run(["sample", str(pid), "5", "-mayDie"], check=True, timeout=10,
                               stdout=log, stderr=subprocess.STDOUT)
            except (OSError, subprocess.SubprocessError) as error:
                print(f"Could not sample process {pid}: {error}", file=log)
    finally:
        for pid in reversed(descendants(process.pid, log)):
            with suppress(ProcessLookupError):
                os.kill(pid, signal.SIGKILL)
        with suppress(ProcessLookupError):
            os.killpg(process.pid, signal.SIGKILL)
        process.wait()


def execute(command, environment, deadline, log):
    with subprocess.Popen(command, env=environment, start_new_session=True,
                          stdout=log, stderr=subprocess.STDOUT) as process:
        try:
            return process.wait(timeout=max(0, deadline - time.monotonic()))
        except subprocess.TimeoutExpired:
            print(f"::error::Test target exceeded {LIMIT} seconds", file=log, flush=True)
            stop_hung_runner(process, log)
            return 124


def run_bundle(bundle, command_tests, environment, deadline, log):
    # swift test --skip-build still looks for every bundle in the package. Run the two
    # framework entry points separately so a partial build is sufficient.
    ran_xctest = False
    if not command_tests:
        # Xcode also runs Swift Testing inside xctest unless explicitly disabled.
        status = execute(["xcrun", "xctest", str(bundle)],
                         dict(environment, SWIFT_TESTING_ENABLED="0"), deadline, log)
        if status:
            return status
        log.seek(0)
        ran_xctest = re.search(r"Executed [1-9]\d* tests?\b", log.read()) is not None

    developer = Path(environment.get("DEVELOPER_DIR") or
                     subprocess.check_output(["xcode-select", "-p"], text=True).strip())
    platform = developer / "Platforms/MacOSX.platform/Developer"
    helper = developer / "Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper"
    command = [str(helper), "--test-bundle-path", str(bundle / "Contents/MacOS" / bundle.stem)]
    if bundle.stem == CLI:
        command.extend(["--filter" if command_tests else "--skip", rf"^{re.escape(COMMAND_SUITE)}(/|$)"])
    command.extend(["--testing-library", "swift-testing"])
    env = dict(environment, DYLD_FRAMEWORK_PATH=str(platform / "Library/Frameworks"),
               DYLD_LIBRARY_PATH=str(platform / "usr/lib"))
    start = log.tell()
    status = execute(command, env, deadline, log)
    log.seek(start)
    output = log.read()
    # Swift Testing reports EX_UNAVAILABLE when the bundle only contains XCTest cases.
    if status == 69 and ran_xctest and "Test run with 0 tests" in output:
        return 0
    if status:
        return status
    if not re.search(r"Test run with [1-9]\d* tests?\b", output):
        print("::error::No Swift Testing cases reported", file=log)
        return 1
    return 0


def run_target(target, bin_path, command_tests):
    started = time.monotonic()
    bundle = bin_path / f"{target}.xctest"
    if not bundle.is_dir():
        return 1, f"::error::Missing test bundle {bundle}"
    with tempfile.TemporaryDirectory(prefix="trail-ci-") as home, \
            tempfile.TemporaryFile(mode="w+", encoding="utf-8", errors="replace") as log:
        environment = dict(os.environ, TRAIL_HOME=home)
        if target == DAEMON:
            environment["SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH"] = "1"
        try:
            status = run_bundle(bundle, command_tests, environment, started + LIMIT, log)
        except (OSError, subprocess.SubprocessError) as error:
            print(f"::error::Could not run {target}: {error}", file=log)
            status = 1
        log.seek(0)
        return status, f"{log.read()}\n{target} exited with {status} in {time.monotonic() - started:.2f}s"


def run_targets(targets, run):
    failures = []

    def report(target, result):
        status, output = result
        print(f"::group::{target}\n{output}\n::endgroup::", flush=True)
        if status != 0:
            failures.append(target)

    # Test bundles are independent once SwiftPM has finished writing to the build directory.
    # Keep the daemon on its own, including when the other bundles have failed.
    with ThreadPoolExecutor(max_workers=2) as pool:
        pending = {pool.submit(run, target): target for target in targets if target != DAEMON}
        for future in as_completed(pending):
            report(pending.pop(future), future.result())
    if DAEMON in targets:
        report(DAEMON, run(DAEMON))
    if failures:
        print("::error::Failed test targets: " + ", ".join(sorted(failures)))
    return int(bool(failures))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bin-path", required=True, type=Path)
    parser.add_argument("--targets", required=True, help="Space-separated test target names")
    parser.add_argument("--command-tests", action="store_true", help=f"Only run {COMMAND_SUITE}")
    args = parser.parse_args(argv)
    targets = args.targets.split()
    if not targets or any(not name.isidentifier() for name in targets) or len(set(targets)) != len(targets):
        parser.error("Expected one or more distinct test targets")
    if args.command_tests and targets != [CLI]:
        parser.error("--command-tests requires only " + CLI)
    return run_targets(targets, lambda target: run_target(target, args.bin_path.resolve(), args.command_tests))


if __name__ == "__main__":
    raise SystemExit(main())
