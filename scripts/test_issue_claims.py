"""Exercise commands and reconciliation without GitHub credentials or network access."""

from copy import deepcopy
from datetime import datetime, timedelta, timezone
from pathlib import Path
import unittest
from unittest.mock import Mock

import issue_claims as claims

START = datetime(2026, 1, 1, tzinfo=timezone.utc)
DAY = timedelta(days=1)
SIGNAL = dict(action="completed", workflow_run=dict(name="Outside review", event="pull_request",
                                                    conclusion="success", pull_requests=[]))
BOT = {"__typename": "Bot", "login": "github-actions[bot]"}
ADA = {"databaseId": 1, "login": "ada"}
GRACE = {"databaseId": 2, "login": "grace"}


def stamp(time):
    return time.isoformat().replace("+00:00", "Z")


def command(user=ADA, body="/claim", identifier=10):
    author = dict(id=user["databaseId"], login=user["login"], type="User")
    return dict(action="created", issue=dict(number=1, state="open"), sender=author,
                repository=dict(owner=dict(id=2)), comment=dict(id=identifier, user=author,
                body=body, created_at=stamp(START)))


def pull(state="OPEN", user=ADA, repo="example/project", base="main"):
    return dict(state=state, author=user, repository=dict(nameWithOwner=repo), baseRefName=base,
                closedAt=None if state == "OPEN" else stamp(START + 6 * DAY))


class Repository:
    repository = "example/project"

    def __init__(self):
        self.row = dict(state="OPEN", locked=False, status=dict(name="Todo"), assignees=dict(nodes=[]),
                        labels=dict(nodes=[dict(name="bug")], pageInfo=dict(hasNextPage=False)),
                        timelineItems=dict(nodes=[]), reopened=dict(nodes=[]))
        self.posts = []
        self.prs = []
        self.now = START
        self.writes = []
        self.unchanged = Mock(return_value=True)

    def issue(self, number):
        return deepcopy(self.row)

    def tracked(self):
        return [1] if claims.PROGRESS in claims.labels(self.row) else []

    def comments(self, number):
        return deepcopy(self.posts)

    def links(self, number):
        return self.prs

    def status(self, issue, name):
        self.writes.append(name)
        self.row["status"] = dict(name=name)

    def label(self, number, add):
        self.writes.append(add)
        tags = self.row["labels"]["nodes"]
        (tags.append if add else tags.remove)(dict(name=claims.PROGRESS))

    def assign(self, number, login, method):
        self.writes.append(method)
        user = ADA if login == "ada" else GRACE
        users = self.row["assignees"]["nodes"]
        (users.append if method == "POST" else users.remove)(user)
        self.row["timelineItems"]["nodes"] = [dict(id=f"event-{len(self.writes)}", actor=BOT,
                                                   assignee=user, createdAt=stamp(self.now))]

    def comment(self, number, body, author=BOT):
        self.writes.append(body)
        self.posts.append(dict(author={"__typename": "User", **author}, body=body, createdAt=stamp(self.now),
                               fullDatabaseId=str(11 + len(self.posts)), lastEditedAt=None))

    def send(self, *args):
        claims.run(self, "issue_comment", command(*args), self.now)

    def sweep(self, days):
        self.now = START + days * DAY
        claims.run(self, "schedule", {}, self.now)


class ClaimTests(unittest.TestCase):
    def setUp(self):
        self.repo = Repository()

    def test_only_new_exact_human_issue_comments(self):
        for change in [dict(action="edited"), dict(issue={"state": "open", "pull_request": {}}),
                       dict(issue={"state": "closed"}), dict(sender={"id": 99})]:
            self.assertIsNone(claims.command(command() | change))
        for body in ["/claim now", "/CLAIM", "/claim\n", " /claim", "/claim $(id)"]:
            self.assertIsNone(claims.command(command(body=body)))
        event = command()
        event["comment"]["user"]["type"] = "Bot"
        self.assertIsNone(claims.command(event))
        self.repo.unchanged.return_value = False
        self.repo.send()
        self.assertEqual([], self.repo.writes)

    def test_eligibility_and_owner(self):
        for tag, user, allowed in [("accepted", ADA, True), ("help wanted", ADA, True),
                                   ("enhancement", ADA, False), ("enhancement", GRACE, True),
                                   ("invalid", GRACE, False), ("in progress", GRACE, False)]:
            repo = Repository()
            repo.row["labels"]["nodes"] = [dict(name=tag)]
            repo.send(user)
            self.assertEqual(bool(repo.posts), allowed, tag)
        for change in [dict(state="CLOSED"), dict(locked=True), dict(status=dict(name="In review")),
                       dict(assignees=dict(nodes=[GRACE]))]:
            repo = Repository()
            repo.row.update(change)
            repo.send()
            self.assertEqual([], repo.writes)

    def test_single_winner_and_only_owner_can_release(self):
        repo = self.repo
        repo.send()
        repo.send()
        repo.send(ADA, "/claim", 12)
        repo.send(GRACE, "/claim", 13)
        repo.send(GRACE, "/unclaim", 14)
        self.assertEqual([ADA], repo.row["assignees"]["nodes"])
        self.assertEqual(1, len(repo.posts))
        self.assertTrue(repo.posts[0]["body"].endswith("<!-- trail-claim:10 -->"))
        self.assertEqual("In progress", claims.status(repo.row))
        repo.send(ADA, "/unclaim", 15)
        repo.send()
        self.assertEqual([], repo.row["assignees"]["nodes"])
        self.assertEqual([], repo.tracked())
        self.assertEqual("Todo", claims.status(repo.row))

    def test_manual_reassignment_and_forged_receipts(self):
        for manual in (True, False):
            repo = Repository()
            repo.send()
            if manual:
                repo.assign(1, "ada", "DELETE")
                repo.assign(1, "ada", "POST")
                claims.latest(repo.row)["actor"] = dict(GRACE, __typename="User")
            else:
                repo.posts[0]["author"] = dict(ADA, __typename="User")
            repo.send(ADA, "/unclaim", 20)
            repo.sweep(10)
            repo.sweep(13)
            self.assertEqual([ADA], repo.row["assignees"]["nodes"])
            self.assertEqual(1, len(repo.posts))

    def test_concurrent_assignment_never_acknowledged_or_removed(self):
        repo = self.repo
        before = repo.issue(1)
        repo.row["assignees"]["nodes"].append(GRACE)
        repo.issue = Mock(side_effect=[before, repo.row])
        repo.send()
        self.assertEqual(["POST"], repo.writes)
        self.assertIn(GRACE, repo.row["assignees"]["nodes"])

    def test_grace_period_and_unrelated_activity(self):
        repo = self.repo
        repo.send()
        repo.sweep(6.99)
        self.assertEqual(1, len(repo.posts))
        repo.sweep(7)
        repo.comment(1, "Any news?", GRACE)
        repo.sweep(8.99)
        self.assertEqual(3, len(repo.posts))
        self.assertIn("trail-warning:11", repo.posts[1]["body"])
        repo.sweep(9)
        self.assertEqual([], repo.tracked())

    def test_owner_update_resets_warning(self):
        repo = self.repo
        repo.send()
        repo.sweep(7)
        repo.sweep(8)
        repo.comment(1, "Working on tests", ADA)
        repo.sweep(9)
        repo.sweep(15)
        self.assertEqual(4, len(repo.posts))
        self.assertEqual([1], repo.tracked())
        repo.sweep(17)
        self.assertEqual([], repo.tracked())

    def test_new_link_during_expiry(self):
        repo = self.repo
        repo.send()
        repo.sweep(7)
        repo.links = Mock(side_effect=[[], [pull()]])
        repo.sweep(9)
        self.assertEqual([1], repo.tracked())

    def test_review_workflow(self):
        workflow = (Path(__file__).resolve().parents[1] / ".github/workflows/issue-claims.yml").read_text()
        self.assertNotIn("pull_request_target", workflow)
        self.assertIn("workflow_run:", workflow)
        self.assertIn("workflows: [Outside review]", workflow)
        self.assertIn("types: [completed]", workflow)
        self.assertIn("github.event.workflow_run.event == 'pull_request'", workflow)
        self.assertIn("github.event.workflow_run.conclusion == 'success'", workflow)
        self.assertIn("ref: refs/heads/main", workflow)
        self.assertNotIn("download-artifact", workflow)

    def test_review_signal_refreshes_current_links_without_expiry(self):
        repo = self.repo
        repo.send()
        repo.prs = [pull()]
        for change in [dict(event="pull_request_review"), dict(conclusion="failure"), dict(name="CI")]:
            event = dict(SIGNAL, workflow_run=dict(SIGNAL["workflow_run"], **change))
            claims.run(repo, "workflow_run", event, repo.now)
        claims.run(repo, "workflow_run", dict(SIGNAL, action="requested"), repo.now)
        self.assertEqual("In progress", claims.status(repo.row))

        # Fork signals can omit PR metadata. An edit can remove the last closing link.
        for links, expected in [([pull()], "In review"), ([], "In progress"),
                                ([pull()], "In review"), ([pull("CLOSED")], "In progress")]:
            repo.prs = links
            claims.run(repo, "workflow_run", SIGNAL, START + 20 * DAY)
            self.assertEqual(expected, claims.status(repo.row))
        self.assertEqual(1, len(repo.posts))

    def test_only_responsible_closing_pr_for_main_protects_claim(self):
        repo = self.repo
        repo.send()
        repo.prs = [pull(user=GRACE), pull(repo="example/other"), pull(base="other")]
        repo.sweep(7)
        self.assertEqual("In progress", claims.status(repo.row))
        repo.prs.extend([pull(), pull()])
        repo.sweep(9)
        self.assertEqual("In review", claims.status(repo.row))
        repo.prs[-1] = pull("CLOSED")
        claims.run(repo, "workflow_run", SIGNAL, repo.now)
        self.assertEqual("In review", claims.status(repo.row))
        repo.prs.pop(-2)
        repo.sweep(10)
        self.assertEqual("In progress", claims.status(repo.row))
        self.assertEqual([1], repo.tracked())
        repo.prs = [pull()]
        repo.sweep(20)
        self.assertEqual("In review", claims.status(repo.row))

    def test_native_close_and_reopen(self):
        repo = self.repo
        repo.send()
        repo.prs = [pull("MERGED")]
        repo.row.update(state="CLOSED", stateReason="COMPLETED")
        repo.sweep(10)
        self.assertEqual("Done", claims.status(repo.row))
        self.assertEqual([], repo.tracked())
        repo.row.update(state="OPEN", reopened=dict(nodes=[dict(createdAt=stamp(repo.now))]))
        claims.run(repo, "issues", dict(issue=dict(number=1), action="reopened"), repo.now)
        repo.sweep(11)
        self.assertEqual([1], repo.tracked())
        self.assertEqual("In progress", claims.status(repo.row))
        self.assertEqual(1, len(repo.posts))

    def test_pagination(self):
        github = object.__new__(claims.GitHub)
        github.query = Mock(side_effect=[dict(issues=dict(nodes=[dict(number=n)],
            pageInfo=dict(hasNextPage=n == 1, endCursor=str(n)))) for n in (1, 2)])
        self.assertEqual([1, 2], github.tracked())
        self.assertEqual("1", github.query.call_args.kwargs["cursor"])
