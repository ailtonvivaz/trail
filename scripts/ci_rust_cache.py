"""Let cargo reuse a build restored on a fresh checkout.

Cargo compiles a crate again when one of its files is newer than the last build, and a checkout makes every
file new. A file with the content it had in the saved build gets back the time it had then; a changed one keeps
the checkout's, so its crate and the crates that use it are compiled again. The same goes for folders, which some
build scripts watch: a folder with the same names in it gets its time back.
"""

import hashlib
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import time
from urllib.parse import urlencode

from ci_cache import signature, timestamps

TARGET = Path("rust/target")
STAMP = TARGET / "ci-inputs.json"
REGISTRY = Path.home() / ".cargo" / "registry" / "src"
PREFIX = "rust-v3"
# GitHub keeps 10 GB for the whole repository and drops the least used beyond that. Compiled crates pack to
# about a quarter of this.
LARGEST_BUILD = 12_000_000_000
# What decides how every crate is compiled, besides the files.
SETTINGS = ("CARGO_PROFILE_DEV_DEBUG", "CARGO_INCREMENTAL", "MACOSX_DEPLOYMENT_TARGET", "RUSTFLAGS")


def keys(system, identity, locks, pr, version):
    """The key to save under and what to start from, best first. main starts over when the pinned crates change,
    which drops the old ones; a pull request compiles only the crates it changed."""
    family = f"{PREFIX}-{system}-{identity}-"
    main = f"{family}main-{locks}-"
    if not pr:
        return main + version, [main]
    pull_request = f"{family}pr-{pr}-"
    return f"{pull_request}{locks}-{version}", [f"{pull_request}{locks}-", pull_request, main, f"{family}main-"]


def version(replaces, run, now):
    """Each run saves what it compiled for the next one, and deletes the build it started from. A run that may
    not delete, as one of a fork, saves once a day: one per push would push the other caches out."""
    return f"run-{run}" if replaces else str(int(now // 86400))


def superseded(caches, key):
    """The builds of the same branch that `key` replaces, whatever crates they pinned."""
    family = re.sub(r"[0-9a-f]+-(run-)?\d+$", "", key)
    if not any(cache["key"] == key for cache in caches):
        return []
    return [cache["id"] for cache in caches
            if cache["key"] != key and re.fullmatch(re.escape(family) + r"[0-9a-f]+-(run-)?\d+", cache["key"])]


def folders(files, previous=None):
    """The folders of `files` with the names in each; those with the same names get back the time they had."""
    names = {}
    for file in files:
        for child in (file, *file.parents):
            if child != child.parent:
                names.setdefault(child.parent, set()).add(child.name)
    snapshot = {}
    for folder, children in names.items():
        key, children = folder.as_posix(), sorted(children)
        if previous is None:
            snapshot[key] = [children, folder.stat().st_mtime_ns]
        elif key in previous and previous[key][0] == children:
            snapshot[key] = previous[key][1]
            os.utime(folder, ns=(snapshot[key], snapshot[key]))
    return snapshot


def settle_registry(source):
    """The pinned crates never change, but unpacking them makes their folders new."""
    for folder, _, _ in os.walk(source):
        os.utime(folder, (0, 0))


def inputs():
    # Everything tracked: crates also embed files of Contracts, skills, Tests and the root.
    for raw in subprocess.check_output(["git", "ls-files", "-z"]).split(b"\0"):
        if raw:
            yield Path(os.fsdecode(raw))


def signatures(files):
    """What each file holds, to tell in a later run which ones changed."""
    return {file.as_posix(): signature(file) for file in files if file.is_file()}


def omit_products(debug):
    """Linked programs are most of the folder and quick to link again; the objects beside them only serve a
    debugger on the Mac. Returns the bytes left out."""
    freed = 0
    for folder in (debug, debug / "deps", debug / "examples"):
        for file in folder.iterdir() if folder.is_dir() else ():
            if not file.is_file() or file.is_symlink():
                continue
            # A build script or a macro library is needed to compile; both live elsewhere or have an extension.
            if file.suffix in (".exe", ".pdb", ".o") or (not file.suffix and os.access(file, os.X_OK)):
                freed += file.stat().st_size
                file.unlink()
    return freed


def main():
    operation = sys.argv[1]
    if operation == "key":
        toolchain = subprocess.check_output(["rustc", "--version", "--verbose"], cwd="rust")
        settings = json.dumps({name: os.getenv(name, "") for name in SETTINGS}).encode()
        identity = hashlib.sha256(toolchain + settings).hexdigest()[:16]
        system = "-".join(filter(None, (os.getenv("KIND"), platform.system(), platform.machine()))).lower()
        key, starts = keys(system, identity, os.environ["LOCKS"][:16], os.getenv("PR"),
                           version(os.getenv("REPLACES") == "true", os.environ["GITHUB_RUN_ID"], time.time()))
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8", newline="\n") as output:
            print(f"key={key}", "starts<<END", *starts, "END", sep="\n", file=output)
    elif operation == "restore":
        saved = json.loads(STAMP.read_text(encoding="utf-8"))
        tracked = list(inputs())
        count = len(timestamps(tracked, saved["files"])), len(folders(tracked, saved["folders"]))
        subprocess.run(["cargo", "fetch", "--locked", "--quiet"], cwd="rust", check=True)
        settle_registry(REGISTRY)
        print("Restored timestamps for {} unchanged files and {} folders.".format(*count))
    elif operation == "save":
        print(f"Kept {omit_products(TARGET / 'debug') // 1_000_000} MB of linked programs out of the cache.")
        size = sum(file.lstat().st_size for file in (TARGET / "debug").rglob("*"))
        print(f"The compiled crates take {size // 1_000_000} MB.")
        if size > LARGEST_BUILD:
            print("::warning::The compiled crates were not saved: they would push the other caches out.")
            return
        tracked = list(inputs())
        STAMP.write_text(json.dumps({"files": timestamps(tracked), "folders": folders(tracked)}), encoding="utf-8")
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
            print("save=true", file=output)
    elif operation == "replace":
        key = os.environ["KEY"]
        caches = f"repos/{os.environ['GITHUB_REPOSITORY']}/actions/caches"
        query = urlencode({"ref": os.environ["GITHUB_REF"], "key": PREFIX, "per_page": 100})
        listing = json.loads(subprocess.check_output(["gh", "api", f"{caches}?{query}"]))
        for cache in superseded(listing["actions_caches"], key):
            subprocess.run(["gh", "api", "--method", "DELETE", f"{caches}/{cache}"], check=True)
            print(f"Deleted the build {cache}, replaced by {key}.")
    else:
        raise ValueError("Unknown cache operation")


if __name__ == "__main__":
    main()
