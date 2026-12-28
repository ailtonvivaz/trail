import os
import unittest
from unittest.mock import patch

import outside_approval as policy


def pull(number=1, author=2, sha="head", **changes):
    pr = dict(number=number, user={"id": author}, draft=False, labels=[], state="open", base={"ref": "main"},
              head=dict(sha=sha, ref="topic", repo={"id": 99}), mergeable=True, mergeable_state="clean")
    return dict(pr, **changes)


def review(reviewer=1, state="APPROVED", sha="head", submitted="2026-02-02T00:00:00Z"):
    return dict(user={"id": reviewer, "login": "reviewer"}, state=state, commit_id=sha, submitted_at=submitted)


class ReviewTests(unittest.TestCase):
    def test_merge_uses_put_with_string_fields_and_the_job_token(self):
        with patch.object(policy.subprocess, "run") as run:
            run.return_value.stdout = '{"merged":true}'
            result = policy.api("repos/example/trail/pulls/7/merge", method="PUT", sha="head", merge_method="squash")
        self.assertEqual(result, {"merged": True})
        run.assert_called_once_with(
            ["gh", "api", "repos/example/trail/pulls/7/merge", "--method", "PUT",
             "-f", "sha=head", "-f", "merge_method=squash"],
            stdout=policy.subprocess.PIPE, text=True, check=True)

    def test_latest_owner_vote(self):
        approve = review()
        request = review(state="CHANGES_REQUESTED")
        for reviews, expected in [
            ([], False),
            ([review(3)], False),
            ([review(None)], False),
            ([review(sha="previous")], False),
            ([approve, review(state="COMMENTED")], True),
            ([approve, review(state="DISMISSED")], False),
            ([approve, request], False),
            ([request, approve], True),
            ([approve, review(3, "CHANGES_REQUESTED", "previous")], False),
            ([approve, review(3, "CHANGES_REQUESTED"), review(3, "DISMISSED")], True),
        ]:
            with self.subTest(reviews=reviews):
                self.assertEqual(policy.approved(reviews, 1, "head", "2026-02-01T00:00:00Z", lambda user: True), expected)

    def test_outside_objections_do_not_block(self):
        votes = [review(3, "CHANGES_REQUESTED"), review()]
        self.assertTrue(policy.approved(votes, 1, "head", "2026-02-01T00:00:00Z", lambda user: False))

    def test_only_open_outside_prs_without_a_hold_qualify(self):
        self.assertTrue(policy.candidate(pull(), 1))
        for pr in [pull(author=1), pull(draft=True), pull(user=None), pull(labels=[{"name": "Do-Not-Merge"}]),
                   pull(labels=[{"name": "hold"}]), pull(labels=[{"name": "NO-MERGE"}]),
                   pull(state="closed"), pull(base={"ref": "release"})]:
            with self.subTest(pr=pr):
                self.assertFalse(policy.candidate(pr, 1))


@patch.dict(os.environ, {"GITHUB_ACTIONS": "true", "GH_TOKEN": "workflow",
                         "GITHUB_REF": "refs/heads/main", "GITHUB_REPOSITORY": "example/trail"})
class ReconcileTests(unittest.TestCase):
    def setUp(self):
        self.pulls = [pull()]
        self.detail = pull()
        self.reviews = [review()]
        self.history = [{"commit": {"committer": {"date": "2026-02-01T00:00:00Z"}}}]
        self.writes = []
        self.run = dict(conclusion="success", event="pull_request", head_sha="head", head_branch="topic",
                        path=".github/workflows/ci.yml", head_repository={"id": 99}, check_suite_id=17)
        self.check = dict(name="CI", head_sha="head", conclusion="success", app={"slug": "github-actions"},
                          check_suite={"id": 17})
        self.checks = [dict(context="CI", integration_id=15368)]
        self.workflow = "original"
        self.rules = [dict(type="required_status_checks", parameters=dict(required_status_checks=self.checks)),
                      dict(type="pull_request", parameters=dict(required_review_thread_resolution=True))]
        self.api = patch.object(policy, "api", side_effect=self.request)
        self.api.start()
        self.addCleanup(self.api.stop)
        logs = patch("builtins.print")
        logs.start()
        self.addCleanup(logs.stop)

    def request(self, path, **fields):
        if fields:
            self.writes.append((path, fields))
            return {"merged": True}
        return {
            "repos/example/trail": {"owner": {"id": 1, "type": "User"}},
            "apps/github-actions": {"id": 15368},
            "repos/example/trail/pulls?state=open&base=main&per_page=100&page=1": self.pulls,
            "repos/example/trail/pulls/1/reviews?per_page=100&page=1": self.reviews,
            "repos/example/trail/pulls/1": self.detail,
            "repos/example/trail/commits?sha=main&path=.github/workflows/outside-approval.yml&per_page=1": self.history,
            "repos/example/trail/rules/branches/main": self.rules,
            "repos/example/trail/actions/workflows/ci.yml/runs?event=pull_request&head_sha=head&per_page=1":
                {"workflow_runs": [self.run]},
            "repos/example/trail/contents/.github/workflows/ci.yml?ref=main": {"sha": "original"},
            "repos/example/trail/contents/.github/workflows/ci.yml?ref=head": {"sha": self.workflow},
            "repos/example/trail/commits/head/check-runs?check_name=CI": {"check_runs": [self.check]},
        }[path]

    def test_dry_run_and_missing_workflow_leave_prs_alone(self):
        policy.reconcile("example/trail")
        self.history = []
        policy.reconcile("example/trail", merge=True)
        self.assertEqual(self.writes, [])

    def test_merging_from_another_branch_is_refused(self):
        with patch.dict(os.environ, {"GITHUB_REF": "refs/heads/topic"}):
            with self.assertRaisesRegex(RuntimeError, "workflow on main"):
                policy.reconcile("example/trail", merge=True)
        self.assertEqual(self.writes, [])

    def test_shared_sha_never_transfers_approval(self):
        for author in [1, 3]:
            self.pulls = [pull(), pull(2, author=author)]
            policy.reconcile("example/trail", merge=True)
        self.assertEqual(self.writes, [])

    def test_only_squash_the_reviewed_head(self):
        policy.reconcile("example/trail", merge=True)
        self.assertEqual(self.writes, [("repos/example/trail/pulls/1/merge",
                                        dict(method="PUT", sha="head", merge_method="squash"))])

    def test_owner_and_unapproved_writers_never_reach_ci_or_merge(self):
        self.pulls = [pull(author=1)]
        policy.reconcile("example/trail", merge=True)
        self.pulls = [pull()]
        self.reviews = [review(3)]
        policy.reconcile("example/trail", merge=True)
        self.assertEqual(self.writes, [])

    def test_an_approval_dismissed_during_ci_stops_the_merge(self):
        def dismiss(*_):
            self.reviews.append(review(state="DISMISSED"))
            return True

        with patch.object(policy, "green_ci", side_effect=dismiss):
            policy.reconcile("example/trail", merge=True)
        self.assertEqual(self.writes, [])

    def test_disabling_or_weakening_protection_stops_automation(self):
        for checks in [[], [dict(context="CI")], [dict(context="CI", integration_id=42)]]:
            self.rules[0]["parameters"]["required_status_checks"] = checks
            with self.assertRaisesRegex(RuntimeError, "Require CI"):
                policy.reconcile("example/trail", merge=True)
        self.rules[0]["parameters"]["required_status_checks"] = self.checks
        self.rules.pop()
        with self.assertRaisesRegex(RuntimeError, "Require CI"):
            policy.reconcile("example/trail", merge=True)
        self.assertEqual(self.writes, [])

    def test_stale_review_draft_conflict_and_holds_after_ci(self):
        for self.detail in [pull(sha="new"), pull(author=1), pull(draft=True), pull(state="closed"),
                            pull(mergeable=None), pull(mergeable_state="blocked"), pull(base={"ref": "next"}),
                            pull(labels=[{"name": "hold"}])]:
            policy.reconcile("example/trail", merge=True)
        self.detail = pull()
        self.reviews = [review(submitted="2026-01-31T23:59:59Z")]
        policy.reconcile("example/trail", merge=True)
        self.assertEqual(self.writes, [])

    def test_fork_ci_must_be_finished_green_and_authentic(self):
        for changes in [dict(conclusion=None), dict(conclusion="skipped"), dict(conclusion="failure"),
                        dict(event="push"), dict(head_sha="old"), dict(path="other"),
                        dict(head_repository={"id": 11}), dict(head_branch="other")]:
            with patch.dict(self.run, changes):
                policy.reconcile("example/trail", merge=True)
        for changes in [dict(conclusion="neutral"), dict(check_suite={"id": 4}), dict(app={"slug": "other"})]:
            with patch.dict(self.check, changes):
                policy.reconcile("example/trail", merge=True)
        self.workflow = "replacement"
        policy.reconcile("example/trail", merge=True)
        self.assertEqual(self.writes, [])

    def test_a_dismissal_on_page_two_revokes_an_approval(self):
        self.reviews = [review()] * 100
        request = self.request

        def paginated(path, **fields):
            if path.endswith("reviews?per_page=100&page=2"):
                return [review(state="DISMISSED")]
            return request(path, **fields)

        with patch.object(policy, "api", side_effect=paginated):
            policy.reconcile("example/trail", merge=True)
        self.assertEqual(self.writes, [])
