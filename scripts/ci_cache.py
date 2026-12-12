"""Keep SwiftPM's incremental inputs stable across fresh checkouts."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import time


STAMP = Path(".build/ci-inputs.json")
# Allow room for one test build and one executable build on main. The latest
# compressed archives measured 2.29 and 2.50 GB. Admission is advisory because
# other runs can save concurrently and the service reports sizes after upload.
RESERVATION = 2_600_000_000
BUDGET = 10_000_000_000


def room_for_pr(listing, kind):
    caches = listing["actions_caches"]
    if len(caches) != listing["total_count"]:
        return False
    # At most one active PR snapshot per build kind across the repository.
    if any(entry["key"].startswith(f"swift-v2-{kind}-pr-") for entry in caches):
        return False
    return sum(entry["size_in_bytes"] for entry in caches) + RESERVATION <= BUDGET


def keys(kind, identity, pr, now):
    prefix = f"swift-v2-{kind}"
    main = f"{prefix}-main-{identity}-"
    # A fixed PR key seeds later pushes without uploading another multi-GB
    # archive for every commit. Refresh the default branch at most weekly.
    key = f"{prefix}-pr-{pr}-{identity}" if pr else main + str(int(now // (7 * 86400)))
    return key, main


def inputs():
    paths = subprocess.check_output(["git", "ls-files", "-z", "--", "Package.swift", "Package.resolved",
                                     "Sources", "Tests", "Contracts", "Executables", "scripts/benchmarks"])
    for raw in paths.split(b"\0"):
        if raw:
            yield Path(os.fsdecode(raw))


def timestamps(paths, previous=None):
    snapshot = {}
    for path in paths:
        if path.is_symlink() or not path.is_file():
            continue
        info = path.stat()
        key = str(path)
        signature = [info.st_mode, hashlib.sha256(path.read_bytes()).hexdigest()]
        if previous is None:
            snapshot[key] = [signature, info.st_mtime_ns]
        elif key in previous:
            saved, stamp = previous[key]
            if signature == saved:
                os.utime(path, ns=(info.st_atime_ns, stamp), follow_symlinks=False)
                snapshot[key] = stamp
    return snapshot


def main():
    operation = sys.argv[1]
    if operation == "key":
        kind = os.environ["KIND"]
        toolchain = subprocess.check_output(["xcodebuild", "-version"])
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-build-version"])
        identity = hashlib.sha256(toolchain + sdk + os.environ["LOCKS"].encode()).hexdigest()
        key, base = keys(kind, identity, os.getenv("PR"), time.time())
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            print(f"key={key}\nbase={base}", file=output)
    elif operation == "restore":
        if STAMP.is_file():
            count = len(timestamps(inputs(), json.loads(STAMP.read_text())))
            print(f"Restored timestamps for {count} unchanged inputs.")
    elif operation == "save":
        if os.getenv("PR"):
            try:
                listing = json.load(sys.stdin)
                if not room_for_pr(listing, os.environ["KIND"]):
                    print("Skipping PR snapshot to stay within the cache budget.")
                    return
            except (ValueError, TypeError, KeyError) as error:
                print(f"Skipping PR snapshot because cache usage is unavailable ({type(error).__name__}).")
                return
        STAMP.parent.mkdir(exist_ok=True)
        STAMP.write_text(json.dumps(timestamps(inputs())))
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            print("save=true", file=output)
    else:
        raise ValueError("Unknown cache operation")


if __name__ == "__main__":
    main()
