"""Build a selection serially in one SwiftPM scratch directory."""

import json
import os
from pathlib import Path
import subprocess
import sys


def build(selection):
    command = ["swift", "build", "--force-resolved-versions", "--disable-index-store"]
    if selection == "all":
        subprocess.run([*command, "--build-tests"], check=True)
        # Evaluate the manifest independently of the PR graph detector, even on fallback.
        package = json.loads(subprocess.check_output(["swift", "package", "dump-package"]))
        targets = sorted(t["name"] for t in package["targets"] if t["type"] == "test")
    else:
        targets = selection.split()
        # SwiftPM accepts repeated --target flags but builds only the last one.
        for target in targets:
            subprocess.run([*command, "--target", target], check=True)
    if not targets or not all(t.isascii() and t.isidentifier() for t in targets):
        raise ValueError("Expected a nonempty selection of test bundles")
    bin_path = Path(subprocess.check_output(["swift", "build", "--show-bin-path"], text=True).strip())
    for name in targets:
        binary = bin_path / f"{name}.xctest/Contents/MacOS" / name
        if not binary.is_file():
            raise FileNotFoundError(binary)
    return bin_path, targets


if __name__ == "__main__":
    path, targets = build(sys.argv[1])
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        print("bin=" + str(path), file=output)
        print("targets=" + " ".join(targets), file=output)
