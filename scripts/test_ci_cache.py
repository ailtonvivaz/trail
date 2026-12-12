import os
from pathlib import Path
import tempfile
import unittest

import ci_cache as ci


class CacheTests(unittest.TestCase):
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

    def test_admission_reserves_space_and_rejects_incomplete_or_duplicate_entries(self):
        limit = ci.BUDGET - ci.RESERVATION
        for count, size, key, expected in [(1, limit, "main", True), (1, limit + 1, "main", False),
                                           (2, 0, "main", False), (1, 0, "swift-v2-tests-pr-9-key", False)]:
            listing = dict(total_count=count, actions_caches=[dict(size_in_bytes=size, key=key)])
            with self.subTest(listing=listing):
                self.assertEqual(ci.room_for_pr(listing, "tests"), expected)


if __name__ == "__main__":
    unittest.main()
