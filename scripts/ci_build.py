"""Build a selection serially in one SwiftPM scratch directory."""

import argparse
import json
import os
from pathlib import Path
import subprocess


def swift_environment():
    # SwiftPM hashes the environment when caching Package.swift. Workflow IDs,
    # output file paths and per-step tokens change on every invocation.
    return {name: os.environ[name] for name in ("HOME", "PATH", "DEVELOPER_DIR", "SDKROOT", "TOOLCHAINS")
            if name in os.environ}


def build(selection):
    env = swift_environment()
    options = ["--manifest-cache", "local"]
    command = ["swift", "build", *options, "--force-resolved-versions", "--disable-index-store",
               "-debug-info-format", "none"]
    if selection == "all":
        subprocess.run([*command, "--build-tests"], check=True, env=env)
        # Evaluate the manifest independently of the PR graph detector, even on fallback.
        manifest = json.loads(subprocess.check_output(["swift", "package", *options, "dump-package"], env=env))
        targets = sorted(t["name"] for t in manifest["targets"] if t["type"] == "test")
    else:
        targets = selection.split()
        # SwiftPM accepts repeated --target flags but builds only the last one.
        for target in targets:
            subprocess.run([*command, "--target", target], check=True, env=env)
    if not targets or not all(t.isascii() and t.isidentifier() for t in targets):
        raise ValueError("Expected a nonempty selection of test bundles")
    bin_path = Path(subprocess.check_output(["swift", "build", *options, "--show-bin-path"], text=True, env=env).strip())
    for name in targets:
        binary = bin_path / f"{name}.xctest/Contents/MacOS" / name
        if not binary.is_file():
            raise FileNotFoundError(binary)
    return bin_path, targets


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("targets")
    path, targets = build(parser.parse_args().targets)
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        print("bin=" + str(path), file=output)
        print("targets=" + " ".join(targets), file=output)
