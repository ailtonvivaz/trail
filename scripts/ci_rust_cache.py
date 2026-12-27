"""Let cargo reuse a build restored on a fresh checkout.

Cargo compiles a crate again when one of its files is newer than the last build, and a checkout makes every
file new. A file with the content it had in the saved build gets back the time it had then; a changed one keeps
the checkout's, so its crate and the crates that use it are compiled again.
"""

import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import time

from ci_cache import timestamps

TARGET = Path("rust/target")
STAMP = TARGET / "ci-inputs.json"
PREFIX = "rust-v1"
# GitHub keeps 10 GB for the whole repository and drops the least used beyond that. Compiled crates pack to
# about a quarter of this.
LARGEST_BUILD = 12_000_000_000
# What decides how every crate is compiled, besides the files.
SETTINGS = ("CARGO_PROFILE_DEV_DEBUG", "CARGO_INCREMENTAL", "MACOSX_DEPLOYMENT_TARGET", "RUSTFLAGS")


def keys(system, identity, pr, now):
    main = f"{PREFIX}-{system}-{identity}-main-"
    pull_request = f"{PREFIX}-{system}-{identity}-pr-{pr}-" if pr else main
    # A new archive a day: older ones keep a smaller part of the build useful, and one per push would push the
    # other caches out.
    return pull_request + str(int(now // 86400)), pull_request, main


def inputs():
    # Everything tracked: crates also embed files of Contracts, skills, Tests and the root.
    for raw in subprocess.check_output(["git", "ls-files", "-z"]).split(b"\0"):
        if raw:
            yield Path(os.fsdecode(raw))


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
        identity = hashlib.sha256(toolchain + settings + os.environ["LOCKS"].encode()).hexdigest()[:16]
        system = "-".join(filter(None, (os.getenv("KIND"), platform.system(), platform.machine()))).lower()
        key, pull_request, base = keys(system, identity, os.getenv("PR"), time.time())
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
            print(f"key={key}\npull-request={pull_request}\nmain={base}", file=output)
    elif operation == "restore":
        count = len(timestamps(inputs(), json.loads(STAMP.read_text(encoding="utf-8"))))
        print(f"Restored timestamps for {count} unchanged inputs.")
    elif operation == "save":
        print(f"Kept {omit_products(TARGET / 'debug') // 1_000_000} MB of linked programs out of the cache.")
        size = sum(file.lstat().st_size for file in (TARGET / "debug").rglob("*"))
        print(f"The compiled crates take {size // 1_000_000} MB.")
        if size > LARGEST_BUILD:
            print("::warning::The compiled crates were not saved: they would push the other caches out.")
            return
        STAMP.write_text(json.dumps(timestamps(inputs())), encoding="utf-8")
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
            print("save=true", file=output)
    else:
        raise ValueError("Unknown cache operation")


if __name__ == "__main__":
    main()
