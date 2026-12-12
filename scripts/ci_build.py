"""Build a selection serially in one SwiftPM scratch directory."""

import argparse
import json
import os
from pathlib import Path
import subprocess

from ci_impact import COMMAND_BUNDLE


def swift_environment():
    # SwiftPM hashes the environment when caching Package.swift. Workflow IDs,
    # output file paths and per-step tokens change on every invocation.
    env = {name: os.environ[name] for name in ("HOME", "PATH", "DEVELOPER_DIR", "SDKROOT", "TOOLCHAINS")
           if name in os.environ}
    # The root manifest also checks for a locally built library on disk.
    env["TRAIL_CI_IDEVICE"] = str(Path("native/TrailIDevice/out/libtrail_idevice.a").is_file())
    return env


def build(selection, *, executables=False, scratch=None):
    package = ["--package-path", "Executables"] if executables else []
    options = [*package, "--scratch-path", str(scratch.resolve())] if scratch else package
    env = swift_environment()
    options = [*options, "--manifest-cache", "local"]
    command = ["swift", "build", *options, "--force-resolved-versions", "--disable-index-store",
               "-debug-info-format", "none"]
    if selection == "all":
        subprocess.run([*command, "--build-tests"], check=True, env=env)
        # Evaluate the manifest independently of the PR graph detector, even on fallback.
        manifest = json.loads(subprocess.check_output(["swift", "package", *options, "dump-package"], env=env))
        targets = sorted(t["name"] for t in manifest["targets"] if t["type"] == "test")
        if executables and COMMAND_BUNDLE not in targets:
            raise ValueError(f"Missing subprocess test target {COMMAND_BUNDLE}")
    elif executables and selection == "skip":
        subprocess.run(command, check=True, env=env)
        targets = []
    elif not executables:
        targets = selection.split()
        # SwiftPM accepts repeated --target flags but builds only the last one.
        for target in targets:
            subprocess.run([*command, "--target", target], check=True, env=env)
    else:
        raise ValueError("Unknown executable test selection")
    if (not targets and not executables) or not all(t.isascii() and t.isidentifier() for t in targets):
        raise ValueError("Expected a nonempty selection of test bundles")
    bin_path = Path(subprocess.check_output(["swift", "build", *options, "--show-bin-path"], text=True, env=env).strip())
    if executables:
        for name in ("trail", "traild"):
            binary = bin_path / name
            if not binary.is_file() or not os.access(binary, os.X_OK):
                raise FileNotFoundError(binary)
    for name in targets:
        binary = bin_path / f"{name}.xctest/Contents/MacOS" / name
        if not binary.is_file():
            raise FileNotFoundError(binary)
    return bin_path, targets


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("targets", nargs="?")
    group.add_argument("--executables", choices=("run", "skip"))
    parser.add_argument("--scratch-path", type=Path)
    args = parser.parse_args()
    if args.executables:
        path, targets = build("all" if args.executables == "run" else "skip",
                              executables=True, scratch=args.scratch_path)
    else:
        path, targets = build(args.targets, scratch=args.scratch_path)
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        print("bin=" + str(path), file=output)
        print("targets=" + " ".join(targets), file=output)
