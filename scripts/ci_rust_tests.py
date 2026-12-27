"""Test the Rust crates that changed since their tests last passed on this system, and the crates that use them.

The build cache carries the files of that run (see ci_rust_cache.py), so the comparison is by content and needs no
history: a failed run leaves the record as it was, and the next one tests the same crates again. Everything is
tested on main, without a record, and when a file no crate owns changed.
"""

import json
import os
from pathlib import Path
import subprocess
import sys

from ci_impact import apple_icon_build, icon_drawing, select
from ci_rust_cache import TARGET, inputs, signatures

# In the folder the cache keeps.
PASSED = TARGET / "debug" / "ci-tested.json"
CRATES = "rust/crates/"


def members():
    """Each crate's folder, the crates of the workspace it uses (also only to build or test), and whether it
    offers test support that its users do not all turn on already."""
    data = json.loads(subprocess.check_output(
        ["cargo", "metadata", "--locked", "--no-deps", "--format-version", "1"], cwd="rust"))
    names = {package["name"] for package in data["packages"]}
    shared, = [package for package in data["packages"] if package["name"] == "trail-test-features"]
    always = {dependency["name"] for dependency in shared["dependencies"] if "testing" in dependency["features"]}
    return {package["name"]: {
        "folder": Path(package["manifest_path"]).parent.name,
        "uses": {dependency["name"] for dependency in package["dependencies"]} & names,
        "support": "testing" in package["features"] and package["name"] not in always,
    } for package in data["packages"]}


def concerns_rust(path):
    if apple_icon_build(path):
        return False
    if path.startswith("Sources/") and not path.startswith(("Sources/Media/", "Sources/Core/")):
        return False
    plan, _ = select([path])
    return plan is None or plan["rust"] == "run"


def reach(start, neighbors):
    """`start` and everything found by following `neighbors`."""
    found, pending = set(start), list(start)
    while pending:
        for name in neighbors(pending.pop()) - found:
            found.add(name)
            pending.append(name)
    return found


def affected(crates, before, now):
    """The crates to test and why. None: all of them."""
    if before is None:
        return None, "No passed run to compare with"
    changed = sorted(path for path in before.keys() | now.keys() if before.get(path) != now.get(path))
    owners = {crate["folder"]: name for name, crate in crates.items()}
    found = set()
    for path in changed:
        drawing = icon_drawing(path)
        if drawing or path.startswith(CRATES):
            folder = "trail-icons" if drawing else path.removeprefix(CRATES).split("/")[0]
            owner = owners.get(folder)
            if owner is None:
                return None, "A crate was added, renamed or removed"
            found.add(owner)
        elif concerns_rust(path):
            return None, "A file no crate owns changed"
    found = reach(found, lambda used: {name for name, crate in crates.items() if used in crate["uses"]})
    return found, f"{len(changed)} files changed since the last passed run"


def arguments(crates, chosen):
    if chosen is None or chosen == crates.keys():
        return ["--workspace"]
    # The crates with test support these use come along: with it cargo gives every crate the features it has in
    # the whole workspace, and uses the cached build instead of making another.
    support = {name for name in reach(chosen, lambda name: crates[name]["uses"]) if crates[name]["support"]}
    selected = [argument for name in sorted(chosen | support) for argument in ("-p", name)]
    return selected + [argument for name in sorted(support) for argument in ("--features", f"{name}/testing")]


def main():
    crates, now = members(), signatures(inputs())
    before = json.loads(PASSED.read_text(encoding="utf-8")) if PASSED.is_file() else None
    if os.environ["EVERYTHING"] == "true":
        chosen, reason = None, "Full validation"
    else:
        chosen, reason = affected(crates, before, now)
    count = len(crates if chosen is None else chosen)
    text = f"{reason}: testing {count} of {len(crates)} crates."
    print(text, flush=True)
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as summary:
        print(text, file=summary)
    if count:
        command = ["cargo", "test", "--locked", "--no-fail-fast", *arguments(crates, chosen)]
        print(" ".join(command), flush=True)
        if code := subprocess.run(command, cwd="rust").returncode:
            sys.exit(code)
    PASSED.write_text(json.dumps(now), encoding="utf-8")


if __name__ == "__main__":
    main()
