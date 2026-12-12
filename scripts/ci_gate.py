"""Require successful jobs and steps for precisely the validated CI selection."""

import json
import os

from ci_impact import FULL, JOBS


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
    check(json.loads(os.environ["NEEDS"]), os.environ["GITHUB_EVENT_NAME"])
