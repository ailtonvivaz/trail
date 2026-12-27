"""Keep SwiftPM's incremental inputs stable across fresh checkouts."""

import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

STAMP = Path(".build/ci-inputs.json")
# The shared Git repositories take about 650 MB. Each job retains its own
# checkouts alongside the matching build database and object files.
REPOSITORIES = 750_000_000
RESERVATION = {"tests": 1_900_000_000}
BUDGET = 10_000_000_000
PREFIX = "swift-v3"


def pr_admission(listing, kind, repositories, ref, build_key):
    """Return whether to save the build and whether it also needs the Git objects."""
    caches = listing["actions_caches"]
    if not isinstance(caches, list) or len(caches) != listing["total_count"]:
        return False, False
    if any(not isinstance(entry, dict) or not isinstance(entry.get("key"), str)
           or type(entry.get("size_in_bytes")) is not int or entry["size_in_bytes"] < 0 for entry in caches):
        return False, False
    # Reserve for every job that can save against the same inventory.
    pending = {name for name in RESERVATION
               if not any(e["key"].startswith(f"{PREFIX}-{name}-pr-") for e in caches)}
    save_build = kind in pending
    # A build can survive eviction of the repositories it references. Allow
    # that PR to repair the missing layer without taking another build slot.
    if not save_build and not any(e["key"] == build_key and e.get("ref") == ref for e in caches):
        return False, False
    outstanding = sum(RESERVATION[name] for name in pending) if save_build else 0
    # The other job may have populated this key since our restore step.
    save_repositories = bool(repositories) and not any(
        e["key"] == repositories and e.get("ref") in (ref, "refs/heads/main") for e in caches)
    if save_repositories:
        outstanding += REPOSITORIES
    if sum(entry["size_in_bytes"] for entry in caches) + outstanding > BUDGET:
        return False, False
    return save_build, save_repositories


def pins(document, name):
    entries = document.get("pins") if isinstance(document, dict) else None
    if not isinstance(entries, list) or not entries:
        raise ValueError(f"{name} needs a nonempty list of pins")

    result = {}
    for index, pin in enumerate(entries):
        identity = pin.get("identity") if isinstance(pin, dict) else None
        if not isinstance(identity, str) or not re.fullmatch(r"[a-z0-9][a-z0-9._-]*", identity):
            raise ValueError(f"{name} has an invalid identity at pins[{index}]")
        if identity in result:
            raise ValueError(f"{name} has duplicate pins for {identity}")

        state = pin.get("state")
        if not isinstance(state, dict):
            raise ValueError(f"{name} needs a state for {identity}")
        fields = {"kind": pin.get("kind"), "location": pin.get("location"),
                  "version": state.get("version"), "revision": state.get("revision")}
        for field, pattern in (
            ("kind", r"(?:remote|local)SourceControl"),
            ("location", r"\S+/[^/\s]+"),
            ("version", r"[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?"),
            ("revision", r"[0-9a-f]{40}"),
        ):
            if not isinstance(fields[field], str) or not re.fullmatch(pattern, fields[field]):
                raise ValueError(f"{name} has an invalid {field} for {identity}")
        fields["location"] = fields["location"].removesuffix(".git")
        result[identity] = fields
    return result


def repository_key(document, name="Package.resolved"):
    resolved = pins(document, name)
    digest = hashlib.sha256(json.dumps(resolved, sort_keys=True).encode()).hexdigest()
    return f"{PREFIX}-repositories-{digest}"


def omit_test_products(scratch):
    # Run after testing. Retain objects and build records so SwiftPM can relink
    # only requested bundles on the next runner. The archive includes out/.
    products = scratch / "out/Products/Debug"
    bundles = list(products.glob("*.xctest"))
    if bundles:
        excluded = Path(tempfile.mkdtemp(prefix="tested-", dir=scratch))
        for bundle in bundles:
            bundle.rename(excluded / bundle.name)
        print(f"Kept {len(bundles)} linked test bundles out of the build cache.")


def keys(kind, identity, pr, now):
    prefix = f"{PREFIX}-{kind}"
    main = f"{prefix}-main-{identity}-"
    # A fixed PR key seeds later pushes without uploading another multi-GB
    # archive for every commit. Refresh the default branch at most weekly.
    key = f"{prefix}-pr-{pr}-{identity}" if pr else main + str(int(now // (7 * 86400)))
    return key, main


def inputs():
    paths = subprocess.check_output(["git", "ls-files", "-z", "--", "Package.swift", "Package.resolved",
                                     "Sources", "Tests", "Contracts", "skills"])
    for raw in paths.split(b"\0"):
        if raw:
            yield Path(os.fsdecode(raw))


def signature(path):
    return [path.stat().st_mode, hashlib.sha256(path.read_bytes()).hexdigest()]


def timestamps(paths, previous=None):
    snapshot = {}
    for path in paths:
        if path.is_symlink() or not path.is_file():
            continue
        info = path.stat()
        key = str(path)
        current = signature(path)
        if previous is None:
            snapshot[key] = [current, info.st_mtime_ns]
        elif key in previous:
            saved, stamp = previous[key]
            if current == saved:
                os.utime(path, ns=(info.st_atime_ns, stamp))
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
            print("repositories=" + repository_key(json.loads(Path("Package.resolved").read_bytes())), file=output)
    elif operation == "restore":
        if STAMP.is_file():
            count = len(timestamps(inputs(), json.loads(STAMP.read_text())))
            print(f"Restored timestamps for {count} unchanged inputs.")
    elif operation == "save":
        repositories = os.getenv("SAVE_REPOSITORIES")
        save = True
        save_repositories = bool(repositories)
        if os.getenv("PR"):
            try:
                listing = json.load(sys.stdin)
                save, save_repositories = pr_admission(
                    listing, os.environ["KIND"], repositories, os.environ["GITHUB_REF"], os.environ["SAVE_KEY"])
                if not save and not save_repositories:
                    print("Skipping PR snapshot to stay within the cache budget.")
                    return
            except (ValueError, TypeError, KeyError) as error:
                print(f"Skipping PR snapshot because cache usage is unavailable ({type(error).__name__}).")
                return
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            if save:
                STAMP.parent.mkdir(exist_ok=True)
                if os.environ["KIND"] == "tests":
                    omit_test_products(STAMP.parent)
                STAMP.write_text(json.dumps(timestamps(inputs())))
                print("save=true", file=output)
            if save_repositories:
                print("repositories=true", file=output)
    else:
        raise ValueError("Unknown cache operation")


if __name__ == "__main__":
    main()
