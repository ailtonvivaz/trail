"""Plan CI from the tested merge tree. Only macOS sees every SwiftPM target."""

import json
import os
from pathlib import PurePosixPath
import re
import subprocess
import sys

JOBS = ("catalogs", "tools", "guides", "repository", "tests", "rust")
TOOL_FILES = {
    ".github/workflows/issue-claims.yml", "scripts/issue_claims.py", "scripts/test_issue_claims.py",
    ".github/workflows/outside-approval.yml", ".github/workflows/outside-review.yml",
    "scripts/outside_approval.py", "scripts/test_outside_approval.py",
    "scripts/bench-ab.py", "scripts/benchmark-cli-e2e.py",
    "scripts/test_bench_ab.py", "scripts/test_benchmark_cli_e2e.py",
    "scripts/test_ci_listener_smoke.py",
    "scripts/verification/perf/perf-result.schema.json",
}
# How Trail is packaged and published. packages.yml rehearses it: the tests of the product read none of it.
PACKAGING = {
    ".github/workflows/packages.yml", ".github/workflows/release.yml", ".github/workflows/mobile-testflight.yml",
    ".github/workflows/pull-request-closed.yml", "scripts/ci-packaging-news.sh",
    "scripts/package-cli.py", "scripts/test_package_cli.py", "scripts/test_install.py",
    "scripts/install.sh", "scripts/install.ps1", "scripts/test-install.ps1",
    "scripts/publish-draft.sh", "scripts/test_publish_draft.py",
}
# Read by the Rust crates' tests.
RUST_INPUTS = ("rust/", "native/", "Tests/Fixtures/")
CATALOGS = {f"Apps/Trail{app}/Resources/Localizable.xcstrings" for app in ("Desktop", "Mobile")}


def icon_drawing(path):
    return path.startswith("Design/Icons/") and path.endswith(".svg")


def apple_icon_build(path):
    return path == "scripts/build-icons.sh" or path.startswith("Plugins/TrailIconsPlugin/")


def plan(jobs, targets=""):
    return {**{name: "run" if name in jobs else "skip" for name in JOBS}, "targets": targets}


FULL = plan(JOBS, "all")


def changed_files(base, head):
    # The first parent of the generated PR merge must be the event's base.
    # --no-renames visits both sides, including moves into documentation.
    if not all(re.fullmatch("[0-9a-f]{40}", sha) for sha in (base, head)):
        raise ValueError("invalid commit")
    if subprocess.check_output(["git", "rev-parse", head + "^1"], text=True).strip() != base:
        raise ValueError("unexpected merge base")
    raw = subprocess.check_output(["git", "diff", "--no-renames", "--raw", "-z", base, head, "--"])
    fields = raw.decode().split("\0")
    if fields.pop() or len(fields) % 2:
        raise ValueError("incomplete diff")
    paths = []
    for header, path in zip(fields[::2], fields[1::2]):
        old, new, _, _, status = header[1:].split()
        if status not in ("A", "M", "D") or {old, new} - {"000000", "100644", "100755"}:
            if PurePosixPath(path).name != "CLAUDE.md":
                raise ValueError("file type or symbolic link changed")
        paths.append(path)
    return paths


def describe():
    return json.loads(subprocess.check_output(["swift", "package", "describe", "--type", "json"], timeout=90))


def affected(package, files, seeds):
    targets = {t["name"]: t for t in package["targets"]}
    if len(targets) != len(package["targets"]) or not all(n.isidentifier() and n.isascii() for n in targets):
        raise ValueError("ambiguous targets")
    if not seeds <= targets.keys():
        raise ValueError("missing target")
    reverse = {name: set() for name in targets}
    for name, target in targets.items():
        if target["type"] == "test" and not target.get("target_dependencies"):
            raise ValueError("test dependencies unavailable")
        for dependency in target.get("target_dependencies", []):
            reverse[dependency].add(name)
    if not all(reverse.get(n) for n in ("TrailLogging", "TrailClient", "TrailMirror")):
        raise ValueError("missing local dependencies")

    changed = set(seeds)
    for path in files:
        owner, = [name for name, t in targets.items() if path.startswith(t["path"] + "/")]
        changed.add(owner)
    pending = list(changed)
    while pending:
        for consumer in reverse[pending.pop()] - changed:
            changed.add(consumer)
            pending.append(consumer)
    declared = {name for name, target in targets.items() if target["type"] == "test"}
    tests = changed & declared
    if not tests or any(name not in tests and not reverse[name] for name in seeds):
        raise ValueError("no matching test bundle")
    # A single --build-tests avoids replanning each target when every bundle is affected.
    return "all" if tests == declared else " ".join(sorted(tests))


def select(paths, graph=None):
    if not paths:
        return FULL, "Empty diff"
    jobs, seeds, files = set(), set(), []
    for path in paths:
        name = PurePosixPath(path).name
        if name in ("AGENTS.md", "CLAUDE.md") or path == "scripts/check-agents-md.sh":
            jobs.add("guides")
            continue
        if path.startswith("Contracts/") or name in ("Package.swift", "Package.resolved", "openapi.yaml",
                                                     "openapi-generator-config.yaml"):
            return FULL, "Contract or package definition"
        elif path.startswith("Apps/") and path.endswith(".xcstrings"):
            jobs.update(("catalogs", "tools"))
            if path in CATALOGS:
                jobs.add("repository")
        elif path in ("scripts/xcstrings.py", "scripts/test_xcstrings.py"):
            jobs.update(("catalogs", "tools"))
        elif icon_drawing(path):
            # Rust tests generate every format. SwiftPM builds the Apple catalog and the apps use its names.
            jobs.update(("rust", "repository"))
            seeds.add("TrailIcons")
        elif apple_icon_build(path):
            seeds.add("TrailIcons")
        elif path in TOOL_FILES or path in PACKAGING or path.startswith(".claude/skills/localize-ui-text/scripts/lochness/"):
            jobs.add("tools")
        elif path == "scripts/ci-listener-smoke.sh":
            jobs.update(("tools", "rust"))
        elif path in ("scripts/ci-deployment-target-gate.sh", "scripts/build-rust.sh", "scripts/build-fold-drawing.sh"):
            jobs.add("rust")
        elif path.startswith("skills/"):
            # Embedded by the CLI and MCP server, and by the installer of Trail Desktop.
            jobs.add("rust")
            seeds.add("TrailAgentSetupTests")
        elif path == "Tests/Support/pairing-sas-vectors.json":
            jobs.add("rust")
            seeds.add("TrailClientTests")
        elif path.startswith(RUST_INPUTS):
            jobs.update(("rust", "tools", "repository"))
            if path.startswith("rust/crates/trail-icons/"):
                seeds.add("TrailIcons")
        elif path.startswith("Tests/Repository/Checks/") or (
            path.startswith("Apps/TrailDesktop/Sources/") and path.endswith(".swift")
        ):
            jobs.add("repository")
        elif path.startswith("Tests/Repository/"):
            return FULL, "Unclassified repository check input"
        elif path.startswith(("Tests/", "Sources/")) and path != "Tests/README.md":
            files.append(path)
            # The repository contracts also read these files directly.
            if path.startswith("Sources/") and path.endswith(".swift"):
                jobs.add("repository")
            # The daemon loads a library made of these modules to draw foldables in 3D.
            if path.startswith(("Sources/Media/", "Sources/Core/TrailLogging/", "Sources/Core/TrailVideoTiming/")):
                jobs.add("rust")
        elif (path in ("LICENSE", "NOTICE", "glama.json", "Tests/README.md", "Design/Icons/README.md") or
              path.startswith(("docs/", ".github/ISSUE_TEMPLATE/")) or
              (path.endswith(".md") and ("/" not in path or path.startswith((".github/", ".claude/"))))):
            continue
        else:
            return FULL, "Unclassified path"

    if not files and not seeds:
        return plan(jobs), "Path selection" if jobs else "Documentation only"
    if graph is None:
        return None, "Resolve SwiftPM dependencies on macOS"
    tests = affected(graph(), files, seeds)
    jobs.add("tests")
    return plan(jobs, tests), "SwiftPM consumers and file readers"


def detect(event, graph):
    if event != "pull_request":
        return FULL, "Full validation"
    try:
        base, head = os.environ["BASE_SHA"], os.environ["GITHUB_SHA"]
        return select(changed_files(base, head), graph)
    except (KeyError, IndexError, ValueError, TypeError, AttributeError, OSError, subprocess.SubprocessError) as error:
        # Never interpolate paths from the diff into a workflow command.
        return FULL, f"Uncertain impact ({type(error).__name__})"


def bundle_summary(result):
    bundles = result["targets"].split()
    if bundles == ["all"]:
        bundles = ["all root bundles"]
    if result["repository"] == "run":
        bundles.append("RepositoryTests")
    return ", ".join(bundles) or "none"


def write_summary(result, reason, summary):
    labels = {"rust": "Rust (trail, traild)", "guides": "Guide symlinks", "repository": "Repository contracts"}
    print(f"## CI impact\n\n{reason}\n\n| Check | Decision |\n|---|---|", file=summary)
    for name in JOBS:
        print(f"| {labels.get(name, name.title())} | {result[name]} |", file=summary)
    print("\nTest bundles — " + bundle_summary(result), file=summary)


def main():
    result, reason = detect(os.environ["GITHUB_EVENT_NAME"], describe if "--graph" in sys.argv else None)
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        print("graph=" + ("true" if result is None else "false"), file=output)
        if result is not None:
            print("plan=" + json.dumps(result), file=output)
    if result is not None:
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
            write_summary(result, reason, summary)


if __name__ == "__main__":
    main()
