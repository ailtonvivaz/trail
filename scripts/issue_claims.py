"""Handle issue commands and reconcile reservations against GitHub's current state."""

from datetime import datetime, timedelta, timezone
import json
import os
import re
import subprocess

PROGRESS = "in progress"
WORKING = "In progress"
REVIEW = "In review"
FREE = {None, "Backlog", "Todo"}
WEEK = timedelta(days=7)
GRACE = timedelta(hours=48)

ISSUE = """
  id state stateReason locked status { name }
  labels(first:100) { nodes { name } pageInfo { hasNextPage } }
  assignees(first:2) { nodes { login databaseId } }
  reopened: timelineItems(last:1, itemTypes:[REOPENED_EVENT]) { nodes { ... on ReopenedEvent { createdAt } } }
  timelineItems(last:1, itemTypes:[ASSIGNED_EVENT, UNASSIGNED_EVENT]) {
    nodes {
      __typename
      ... on AssignedEvent { id createdAt actor { login __typename } assignee { ... on User { databaseId } } }
      ... on UnassignedEvent { id createdAt }
    }
  }
"""
LINKS = """
  closedByPullRequestsReferences(first:100, after:$cursor, includeClosedPrs:true) {
    nodes { repository { nameWithOwner } baseRefName state closedAt author { ... on User { databaseId } } }
    pageInfo { hasNextPage endCursor }
  }
"""
COMMENTS = """
  comments(first:100, after:$cursor) {
    nodes { fullDatabaseId createdAt lastEditedAt author { __typename login ... on User { databaseId } } body }
    pageInfo { hasNextPage endCursor }
  }
"""


def api(path, method="GET", **data):
    args = ["gh", "api", path, "--method", method]
    if data:
        args.extend(["--input", "-"])
    result = subprocess.run(args, input=json.dumps(data) if data else None, text=True,
                            stdout=subprocess.PIPE, check=True, timeout=30)
    return json.loads(result.stdout)


class GitHub:
    def __init__(self, repository):
        self.repository = repository
        self.path = f"repos/{repository}/issues"
        self.owner, self.name = repository.split("/")
        statuses = self.query("planningStatuses(first:100) { nodes { name id } }")
        self.statuses = {s["name"]: s["id"] for s in statuses["planningStatuses"]["nodes"]}
        for name in (WORKING, REVIEW, "Backlog", "Todo", "Done"):
            if name not in self.statuses:
                raise RuntimeError(f"Missing issue status: {name}")

    def query(self, fields, **variables):
        params = "$owner:String!, $name:String!"
        if "number" in variables:
            params += ", $number:Int!"
        if "cursor" in variables:
            params += ", $cursor:String"
        query = f"query({params}) {{ repository(owner:$owner,name:$name) {{ {fields} }} }}"
        result = api("graphql", "POST", query=query, variables=dict(owner=self.owner, name=self.name, **variables))
        return result["data"]["repository"]

    def pages(self, field, selection, number=None):
        cursor = None
        while True:
            if number is None:
                page = self.query(selection, cursor=cursor)[field]
            else:
                issue = self.query("issue(number:$number) {" + selection + "}", number=number, cursor=cursor)["issue"]
                page = issue[field]
            yield from page["nodes"]
            if not page["pageInfo"]["hasNextPage"]:
                return
            cursor = page["pageInfo"]["endCursor"]

    def tracked(self):
        rows = self.pages("issues", 'issues(first:100,after:$cursor,labels:["in progress"]) '
                          '{ nodes { number } pageInfo { hasNextPage endCursor } }')
        return [row["number"] for row in rows]

    def issue(self, number):
        return self.query("issue(number:$number) {" + ISSUE + "}", number=number)["issue"]

    def comments(self, number):
        return list(self.pages("comments", COMMENTS, number))

    def links(self, number):
        return self.pages("closedByPullRequestsReferences", LINKS, number)

    def status(self, issue, name):
        if status(issue) != name:
            mutation = """mutation($input:SetIssueStatusInput!) {
              setIssueStatus(input:$input) { issue { status { name } } }
            }"""
            api("graphql", "POST", query=mutation, variables={"input": {
                "issueId": issue["id"], "statusId": self.statuses[name]}})

    def assign(self, number, login, method):
        api(f"{self.path}/{number}/assignees", method, assignees=[login])

    def label(self, number, add):
        path = f"{self.path}/{number}/labels"
        if add:
            api(path, "POST", labels=[PROGRESS])
        else:
            api(path + "/in%20progress", "DELETE")

    def unchanged(self, request):
        current = api(f"{self.path}/comments/{request['id']}")
        return (current["body"] == request["body"] and current["user"]["id"] == request["user"]["id"]
                and current["updated_at"] == request["created_at"])

    def comment(self, number, body):
        api(f"{self.path}/{number}/comments", "POST", body=body)


def status(issue):
    return (issue["status"] or {}).get("name")


def labels(issue):
    return {label["name"].casefold() for label in issue["labels"]["nodes"]}


def latest(issue):
    events = issue["timelineItems"]["nodes"]
    return events[-1] if events else {}


def bot(actor):
    return actor and actor["__typename"] == "Bot" and actor["login"] in ("github-actions", "github-actions[bot]")


def command(event):
    issue = event.get("issue", {})
    comment = event.get("comment", {})
    user = comment.get("user") or {}
    if (event.get("action") == "created" and issue.get("state") == "open" and "pull_request" not in issue
            and user.get("type") == "User" and user["id"] == event["sender"]["id"]
            and type(comment.get("id")) is int and comment["body"] in ("/claim", "/unclaim")):
        return comment
    return None


def claim(github, number, request, owner):
    user = request["user"]
    issue = github.issue(number)
    tags = labels(issue)
    if (issue["state"] != "OPEN" or issue["locked"] or issue["assignees"]["nodes"]
            or status(issue) not in FREE or PROGRESS in tags or issue["labels"]["pageInfo"]["hasNextPage"]
            or tags & {"duplicate", "invalid", "wontfix"}
            or not (tags & {"bug", "accepted", "help wanted"} or user["id"] == owner)
            or latest(issue).get("createdAt", "") >= request["created_at"]):
        return

    # Adding a single assignee preserves any concurrent manual assignment. GitHub can
    # silently skip an ineligible user, so only acknowledge a verified assignment.
    github.assign(number, user["login"], "POST")
    assigned = github.issue(number)
    event = latest(assigned)
    if (assigned["state"] != "OPEN" or not bot(event.get("actor"))
            or (event["assignee"] or {}).get("databaseId") != user["id"]
            or assigned["assignees"]["nodes"] != [dict(databaseId=user["id"], login=user["login"])]):
        return
    github.label(number, True)
    current = github.issue(number)
    if not same_assignment(assigned, current) or PROGRESS not in labels(current):
        return
    if status(current) in FREE:
        github.status(current, WORKING)
    current = github.issue(number)
    if same_assignment(assigned, current) and PROGRESS in labels(current) and status(current) == WORKING:
        previous = status(issue) or "Backlog"
        github.comment(number, f"@{user['login']}, this issue is yours. Post an update here or open a pull request "
                       "within seven days. Comment `/unclaim` to release it.\n\n"
                       f"<!-- trail-assignment:{event['id']}:{previous} -->\n<!-- trail-claim:{request['id']} -->")


def same_assignment(before, after):
    return (before["state"] == after["state"] and before["assignees"] == after["assignees"]
            and latest(before) == latest(after))


def instant(value):
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def receipt(issue, comments):
    # An assignment event is unique even when a maintainer reassigns the same person.
    event = latest(issue)
    if not bot(event.get("actor")):
        return None
    for comment in comments:
        if bot(comment["author"]) and not comment["lastEditedAt"]:
            match = re.search(r"<!-- trail-assignment:([^:\s]+):(Backlog|Todo) -->\n<!-- trail-claim:(\d+) -->\Z",
                              comment["body"])
            if match and match[1] == event["id"]:
                return comment, match[2]
    return None


def review_state(github, number, user):
    # GitHub resolves closing keywords and explicit links. A mere mention has no authority.
    closed = []
    for pr in github.links(number):
        if (pr["repository"]["nameWithOwner"] != github.repository or pr["baseRefName"] != "main"
                or (pr["author"] or {}).get("databaseId") != user["databaseId"]):
            continue
        if pr["state"] == "OPEN":
            return REVIEW, None
        if pr["closedAt"]:
            closed.append(instant(pr["closedAt"]))
    return WORKING, max(closed, default=None)


def release(github, number, issue, user, previous):
    current = github.issue(number)
    if (not same_assignment(issue, current) or PROGRESS not in labels(current)
            or status(current) not in (WORKING, REVIEW) or current["locked"]):
        return
    github.assign(number, user["login"], "DELETE")
    free = github.issue(number)
    if free["assignees"]["nodes"] or free["state"] != "OPEN":
        return
    if status(free) in (WORKING, REVIEW):
        github.status(free, previous)
    current = github.issue(number)
    if same_assignment(free, current) and PROGRESS in labels(current):
        github.label(number, False)
        if same_assignment(free, github.issue(number)):
            github.comment(number, "This issue is available again.")


def reconcile(github, number, now, *, request=None, expire=False, reopen=False):
    issue = github.issue(number)
    if PROGRESS not in labels(issue):
        if (not reopen or issue["state"] != "OPEN" or not issue["reopened"]["nodes"]
                or status(issue) not in FREE | {"Done", "Not planned", "Duplicate"}
                or not bot(latest(issue).get("actor")) or len(issue["assignees"]["nodes"]) != 1):
            return
        reservation = receipt(issue, github.comments(number))
        if not reservation or reservation[0]["createdAt"] >= issue["reopened"]["nodes"][0]["createdAt"]:
            return
        current = github.issue(number)
        if not same_assignment(issue, current) or status(current) != status(issue):
            return
        github.label(number, True)
        issue = github.issue(number)
        if not same_assignment(current, issue) or status(issue) != status(current) or PROGRESS not in labels(issue):
            return
        github.status(issue, WORKING)
        issue = github.issue(number)
    if issue["state"] == "CLOSED":
        if status(issue) in (REVIEW, WORKING):
            github.status(issue, {"NOT_PLANNED": "Not planned", "DUPLICATE": "Duplicate"}.get(
                issue["stateReason"], "Done"))
        current = github.issue(number)
        if current["state"] == "CLOSED" and PROGRESS in labels(current):
            github.label(number, False)
        return

    users = issue["assignees"]["nodes"]
    if len(users) != 1 or status(issue) not in (WORKING, REVIEW):
        return
    user = users[0]
    if request and request["user"]["id"] != user["databaseId"]:
        return
    desired, last_pr = review_state(github, number, user)
    if status(issue) != desired:
        current = github.issue(number)
        if not same_assignment(issue, current) or PROGRESS not in labels(current) or status(current) != status(issue):
            return
        github.status(current, desired)

    if not (request or expire) or not bot(latest(issue).get("actor")):
        return
    comments = github.comments(number)
    reservation = receipt(issue, comments)
    if not reservation:
        return
    confirmation, previous = reservation
    if request:
        if request["id"] > int(confirmation["fullDatabaseId"]):
            release(github, number, issue, user, previous)
        return
    if desired == REVIEW or issue["locked"]:
        return

    activity = instant(confirmation["createdAt"])
    for reopened in issue["reopened"]["nodes"]:
        activity = max(activity, instant(reopened["createdAt"]))
    if last_pr:
        activity = max(activity, last_pr)
    warning = None
    marker = f"<!-- trail-warning:{confirmation['fullDatabaseId']} -->"
    for comment in comments:
        if (comment["author"] or {}).get("databaseId") == user["databaseId"]:
            activity = max(activity, instant(comment["createdAt"]))
        if bot(comment["author"]) and not comment["lastEditedAt"] and marker in comment["body"].splitlines():
            warning = instant(comment["createdAt"])

    if now - activity < WEEK:
        return
    current = github.issue(number)
    if not same_assignment(issue, current) or PROGRESS not in labels(current):
        return
    if (current["locked"] or status(current) != WORKING or github.comments(number) != comments
            or review_state(github, number, user) != (desired, last_pr)):
        return
    if not warning or warning < activity + WEEK:
        github.comment(number, f"@{user['login']}, are you still working on this? Please comment here or open a "
                       f"linked pull request within 48 hours to keep your claim.\n\n{marker}")
    elif now - warning >= GRACE:
        release(github, number, issue, user, previous)


def run(github, event_name, event, now):
    if event_name == "issue_comment":
        request = command(event)
        if not request or not github.unchanged(request):
            return
        number = event["issue"]["number"]
        if request["body"] == "/claim":
            claim(github, number, request, event["repository"]["owner"]["id"])
        else:
            reconcile(github, number, now, request=request)
    elif event_name == "issues":
        reconcile(github, event["issue"]["number"], now, reopen=event["action"] == "reopened")
    elif event_name in ("workflow_run", "schedule"):
        if event_name == "workflow_run":
            signal = event.get("workflow_run", {})
            if (event.get("action") != "completed" or signal.get("name") != "Outside review"
                    or signal.get("event") != "pull_request" or signal.get("conclusion") != "success"):
                return
        # Edited and closed PRs may have lost every link. Refresh both old and new targets.
        for number in github.tracked():
            reconcile(github, number, now, expire=event_name == "schedule")


if __name__ == "__main__":
    with open(os.environ["GITHUB_EVENT_PATH"]) as stream:
        run(GitHub(os.environ["GITHUB_REPOSITORY"]), os.environ["GITHUB_EVENT_NAME"],
            json.load(stream), datetime.now(timezone.utc))
