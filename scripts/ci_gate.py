"""Require successful jobs and steps for precisely the validated CI selection."""

import argparse
import json
import os
from xml.etree import ElementTree

from ci_impact import FULL, JOBS


REPOSITORY_CHECKS = {
    "CanvasCatalogParityTests.catalogsAgreeOnCanvasKeys",
    "PlatformBoundaryTests.platformChecksStayInPlatform",
    "TrailLoggingBoundaryTests.noOtherLogger",
    "TrailLoggingBoundaryTests.areaOwnership",
    "TrailLoggingBoundaryTests.safeConformancesArePinned",
    "R1ArchitectureContractTests.androidRunnerSessionBoundary",
    "R1ArchitectureContractTests.runtimeImportBoundary",
    "R1ArchitectureContractTests.publicProtocolDoesNotDrift",
}


def check_repository(report):
    # A successful Swift invocation can still omit a suite behind a platform guard.
    passed = set()
    for case in ElementTree.parse(report).iter("testcase"):
        suite = case.attrib["classname"].split(".")[-1]
        name = case.attrib["name"].split("(")[0]
        if not any(child.tag in ("failure", "error", "skipped") for child in case):
            passed.add(f"{suite}.{name}")
    if missing := REPOSITORY_CHECKS - passed:
        raise ValueError(f"Missing or unsuccessful repository checks: {sorted(missing)}")
    print(f"Verified {len(REPOSITORY_CHECKS)} repository checks on this platform.")


def check(needs, event):
    if set(needs) != {"changes", "graph", *JOBS} or needs["changes"]["result"] != "success":
        raise ValueError("Missing job or failed change detection")
    if needs["changes"]["outputs"].get("pins") != "success":
        raise ValueError("SwiftPM pin verification did not pass")
    graph = needs["changes"]["outputs"]["graph"]
    if graph not in ("true", "false"):
        raise ValueError("Missing graph decision")
    required = graph == "true"
    if needs["graph"]["result"] != ("success" if required else "skipped"):
        raise ValueError("Unexpected SwiftPM graph result")
    plan = json.loads(needs["graph" if required else "changes"]["outputs"]["plan"])
    if event != "pull_request" and plan != FULL:
        raise ValueError("Main and manual runs require every check")
    if (plan["tests"] == "run") != bool(plan["targets"].split()):
        raise ValueError("Test job and bundle selection disagree")
    if plan["command"] == "run" and plan["executables"] != "run":
        raise ValueError("Command tests require the executables")
    if required and plan["tests"] != "run":
        raise ValueError("Graph analysis did not select any tests")
    for name in (*JOBS, "command"):
        expected = {"run": "success", "skip": "skipped"}[plan[name]]
        if name == "command":
            if plan["executables"] == "skip" and plan[name] == "skip":
                continue
            actual = needs["executables"]["outputs"]["command"]
        else:
            actual = needs[name]["result"]
        print(f"{name} — {actual} (expected {expected})")
        if actual != expected:
            raise ValueError(f"Unexpected result for {name}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--repository-report")
    args = parser.parse_args()
    if args.repository_report:
        check_repository(args.repository_report)
    else:
        check(json.loads(os.environ["NEEDS"]), os.environ["GITHUB_EVENT_NAME"])
