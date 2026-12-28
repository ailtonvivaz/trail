"""Squash outside contributions approved by the repository owner. Read-only unless --merge is set."""

import argparse
from collections import Counter
import json
import os
import subprocess

HOLD = {"do-not-merge", "hold", "no-merge"}


def api(path, *, method="GET", **fields):
    args = ["gh", "api", path, "--method", method]
    for key, value in fields.items():
        args.extend(["-f", f"{key}={value}"])
    result = subprocess.run(args, stdout=subprocess.PIPE, text=True, check=True)
    return json.loads(result.stdout)


def pages(path):
    separator = "&" if "?" in path else "?"
    page = 1
    while True:
        rows = api(f"{path}{separator}per_page=100&page={page}")
        yield from rows
        if len(rows) < 100:
            return
        page += 1


def candidate(pr, owner):
    author = (pr["user"] or {}).get("id")
    return (author is not None and author != owner and pr["state"] == "open" and pr["base"]["ref"] == "main"
            and not pr["draft"] and not any(label["name"].casefold() in HOLD for label in pr["labels"]))


def approved(reviews, owner, sha, since, can_write):
    # Reviews arrive oldest first. Comments leave a decision in place.
    latest = {}
    for review in reviews:
        reviewer = (review["user"] or {}).get("id")
        if reviewer and review["state"] in ("APPROVED", "CHANGES_REQUESTED", "DISMISSED"):
            latest[reviewer] = review
    vote = latest.get(owner)
    if not vote or vote["state"] != "APPROVED" or vote["commit_id"] != sha or vote["submitted_at"] <= since:
        return False
    return not any(review["state"] == "CHANGES_REQUESTED" and can_write(review["user"])
                   for review in latest.values())


def protected(repo):
    checks = set()
    conversations = False
    for rule in api(f"{repo}/rules/branches/main"):
        if rule["type"] == "required_status_checks":
            for check in rule["parameters"]["required_status_checks"]:
                checks.add((check["context"], check.get("integration_id")))
        if rule["type"] == "pull_request" and rule["parameters"]["required_review_thread_resolution"]:
            conversations = True
    return conversations and ("CI", api("apps/github-actions")["id"]) in checks


def green_ci(repo, pr):
    # A green check with the same name can come from a different Actions workflow.
    sha = pr["head"]["sha"]
    runs = api(f"{repo}/actions/workflows/ci.yml/runs?event=pull_request&head_sha={sha}&per_page=1")
    if not runs["workflow_runs"]:
        return False
    run = runs["workflow_runs"][0]
    if (run["event"] != "pull_request" or run["head_sha"] != sha
            or run["conclusion"] != "success" or run["path"] != ".github/workflows/ci.yml"
            or run["head_branch"] != pr["head"]["ref"]
            or not pr["head"]["repo"] or (run["head_repository"] or {}).get("id") != pr["head"]["repo"]["id"]):
        return False
    # Even a genuine run can use a replacement workflow supplied by the pull request.
    workflow = f"{repo}/contents/.github/workflows/ci.yml"
    if api(f"{workflow}?ref={sha}")["sha"] != api(f"{workflow}?ref=main")["sha"]:
        return False
    checks = api(f"{repo}/commits/{sha}/check-runs?check_name=CI")
    return any(check["name"] == "CI" and check["head_sha"] == sha and check["conclusion"] == "success"
               and check["app"]["slug"] == "github-actions" and check["check_suite"]["id"] == run["check_suite_id"]
               for check in checks["check_runs"])


def reconcile(repository, merge=False):
    if merge and (os.getenv("GITHUB_ACTIONS") != "true" or os.getenv("GITHUB_REPOSITORY") != repository
                  or os.getenv("GITHUB_REF") != "refs/heads/main" or not os.getenv("GH_TOKEN")):
        raise RuntimeError("Automatic squash requires a workflow on main")
    repo = f"repos/{repository}"
    account = api(repo)["owner"]
    owner = account["id"]
    if account["type"] != "User" or not owner:
        raise ValueError("A personal repository is required")

    pulls = list(pages(f"{repo}/pulls?state=open&base=main"))
    counts = Counter(pr["head"]["sha"] for pr in pulls)
    candidates = [pr for pr in pulls if candidate(pr, owner) and counts[pr["head"]["sha"]] == 1]
    if not candidates:
        print("No outside pull requests eligible for review")
        return
    if not protected(repo):
        raise RuntimeError("Require CI from GitHub Actions and resolved conversations on main")

    # Ignore reviews from before this workflow landed. GitHub returns both dates in UTC.
    history = api(f"{repo}/commits?sha=main&path=.github/workflows/outside-approval.yml&per_page=1")
    if not history:
        print("Automatic squash is not installed on main")
        return
    since = history[0]["commit"]["committer"]["date"]

    def can_write(user):
        access = api(f"{repo}/collaborators/{user['login']}/permission")
        return access["permission"] in ("admin", "write", "maintain")

    for pr in candidates:
        number = pr["number"]
        sha = pr["head"]["sha"]
        path = f"{repo}/pulls/{number}"
        if not approved(pages(f"{path}/reviews"), owner, sha, since, can_write):
            print(f"#{number} waiting for owner approval")
            continue
        if not green_ci(repo, pr):
            print(f"#{number} waiting for verified CI")
            continue

        # Recheck the PR after CI. GitHub enforces branch rules and the expected head at merge time.
        fresh = api(path)
        if (not candidate(fresh, owner) or fresh["head"]["sha"] != sha
                or fresh["mergeable"] is not True or fresh["mergeable_state"] != "clean"):
            continue
        if not approved(pages(f"{path}/reviews"), owner, sha, since, can_write):
            continue
        if not merge:
            print(f"Would squash #{number} at {sha}")
            continue
        result = api(f"{path}/merge", method="PUT", sha=sha, merge_method="squash")
        if not result["merged"]:
            raise RuntimeError(f"GitHub declined the merge of #{number}")
        print(f"Squashed #{number}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repository")
    parser.add_argument("--merge", action="store_true")
    args = parser.parse_args()
    reconcile(args.repository, args.merge)
