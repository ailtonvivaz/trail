import json
import os
from pathlib import Path
import tempfile
import unittest

import ci_cache as ci


class CacheTests(unittest.TestCase):
    def test_only_linked_test_bundles_leave_the_snapshot(self):
        with tempfile.TemporaryDirectory() as temp:
            scratch = Path(temp)
            products = scratch / "out/Products/Debug"
            products.mkdir(parents=True)
            (scratch / "debug").symlink_to(products)
            for name in ("One.xctest", "Two.xctest", "Shared.bundle", "Module.o", "Tool"):
                (products / name).mkdir()
            ci.omit_test_products(scratch)
            ci.omit_test_products(scratch)
            self.assertEqual(sorted(p.name for p in products.iterdir()), ["Module.o", "Shared.bundle", "Tool"])
            self.assertEqual(len(list(scratch.glob("tested-*/*.xctest"))), 2)

    def test_only_unchanged_regular_files_recover_their_timestamps(self):
        with tempfile.TemporaryDirectory() as temp:
            same, edit, mode, link = [Path(temp) / name for name in ["same", "edit", "mode", "link"]]
            for path in (same, edit, mode):
                path.write_text("one")
                os.utime(path, ns=(1234567890, 1234567890))
            link.symlink_to(edit)
            files = [same, edit, mode, link]
            saved = ci.timestamps(files)
            self.assertNotIn(str(link), saved)
            edit.write_text("two")
            mode.chmod(0o755)
            for path in (same, edit, mode):
                os.utime(path, ns=(2000000000, 2000000000))
            self.assertEqual(ci.timestamps(files, saved), {str(same): 1234567890})
            self.assertEqual([f.stat().st_mtime_ns for f in files],
                             [1234567890, 2000000000, 2000000000, 2000000000])

    def test_pr_key_is_stable_and_only_falls_back_to_compatible_main(self):
        key, base = ci.keys("tests", "hash", "23", 0)
        self.assertEqual(ci.keys("tests", "hash", "23", 604800), (key, base))
        self.assertTrue(ci.keys("tests", "hash", "", 0)[0].startswith(base))
        self.assertFalse(key.startswith(base))
        for kind, sha, pr in [("tests", "other", "23"), ("executables", "hash", "23"),
                              ("tests", "hash", "24")]:
            self.assertNotEqual(ci.keys(kind, sha, pr, 0)[0], key)
        self.assertNotEqual(ci.keys("tests", "hash", "", 0), ci.keys("tests", "hash", "", 604800))

    def test_shared_repositories_depend_on_pins_and_not_the_manifest(self):
        root = {"originHash": "one", "pins": [
            {"identity": name, "kind": "remoteSourceControl", "location": f"https://example.com/{name}",
             "state": {"version": "1.2.3", "revision": "a" * 40}} for name in ("one", "two")
        ]}
        key = ci.repository_key(root)
        root["originHash"] = "two"
        root["pins"].reverse()
        self.assertEqual(ci.repository_key(root), key)
        root["pins"][0]["state"]["revision"] = "b" * 40
        self.assertNotEqual(ci.repository_key(root), key)

    def test_a_malformed_lockfile_has_no_key(self):
        def pin(**changes):
            state = {"version": "1.2.3", "revision": "a" * 40} | changes.pop("state", {})
            return {"identity": "example", "kind": "remoteSourceControl",
                    "location": "https://example.com/example", "state": state} | changes
        ci.repository_key({"pins": [pin()]})
        for document in [None, {}, {"pins": []}, {"pins": {}}, {"pins": [None]}, {"pins": [pin(), pin()]},
                         {"pins": [pin(identity="")]}, {"pins": [pin(kind=None)]}, {"pins": [pin(location=" ")]},
                         {"pins": [pin(state={"revision": "abc"})]}, {"pins": [pin(state={"version": 123})]}]:
            with self.subTest(document=document), self.assertRaises(ValueError):
                ci.repository_key(document)

    def test_admission_reserves_space_for_concurrent_jobs_and_is_fail_closed(self):
        limit = ci.BUDGET - sum(ci.RESERVATION.values()) - ci.REPOSITORIES
        for count, size, key, expected in [(1, limit, "main", True), (1, limit + 1, "main", False),
                                           (2, 0, "main", False), (1, -1, "main", False),
                                           (1, 0, "swift-v3-tests-pr-9-key", False)]:
            listing = dict(total_count=count, actions_caches=[dict(size_in_bytes=size, key=key)])
            with self.subTest(listing=listing):
                self.assertEqual(ci.pr_admission(listing, "tests", "repos", "refs/pull/23/merge", "new"),
                                 (expected, expected))

    def test_only_visible_repositories_count_as_already_saved(self):
        ref = "refs/pull/23/merge"
        caches = [dict(key="main", size_in_bytes=ci.BUDGET - ci.RESERVATION["tests"] - 200),
                  dict(key="cargo-v1-id", size_in_bytes=100),
                  dict(key="repos", size_in_bytes=100, ref=ref)]
        listing = dict(total_count=len(caches), actions_caches=caches)
        self.assertEqual(ci.pr_admission(listing, "tests", "repos", ref, "new"), (True, False))
        caches[-1]["ref"] = "refs/heads/main"
        self.assertEqual(ci.pr_admission(listing, "tests", "repos", ref, "new"), (True, False))
        caches[-1]["ref"] = "refs/pull/24/merge"
        self.assertEqual(ci.pr_admission(listing, "tests", "repos", ref, "new"), (False, False))
        self.assertEqual(ci.pr_admission(listing, "tests", "", ref, "new"), (True, False))

    def test_existing_pr_can_repair_evicted_repositories_without_saving_another_build(self):
        ref = "refs/pull/23/merge"
        key = "swift-v3-tests-pr-23-id"
        entry = dict(key=key, ref=ref, size_in_bytes=ci.BUDGET - ci.REPOSITORIES)
        listing = dict(total_count=1, actions_caches=[entry])
        self.assertEqual(ci.pr_admission(listing, "tests", "repos", ref, key), (False, True))
        self.assertEqual(ci.pr_admission(listing, "tests", "repos", ref, "other"), (False, False))
        entry["size_in_bytes"] += 1
        self.assertEqual(ci.pr_admission(listing, "tests", "repos", ref, key), (False, False))


if __name__ == "__main__":
    unittest.main()
