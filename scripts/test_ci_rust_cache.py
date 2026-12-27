from contextlib import chdir
import json
import os
from pathlib import Path
import tempfile
import unittest

import ci_cache
import ci_rust_cache


class RustCacheTests(unittest.TestCase):
    def test_a_pull_request_starts_from_its_last_build_then_from_main(self):
        key, starts = ci_rust_cache.keys("linux-x86_64", "abc", "f0", "7", "run-3")
        family = "rust-v3-linux-x86_64-abc-"
        self.assertEqual(key, family + "pr-7-f0-run-3")
        # With other pinned crates too: only those are compiled.
        self.assertEqual(starts, [family + start for start in ("pr-7-f0-", "pr-7-", "main-f0-", "main-")])
        # Request 7 never takes the build of request 70.
        other = ci_rust_cache.keys("linux-x86_64", "abc", "f0", "70", "run-3")[0]
        self.assertFalse(any(other.startswith(start) for start in starts))

    def test_main_starts_over_when_the_pinned_crates_change(self):
        key, starts = ci_rust_cache.keys("linux-x86_64", "abc", "f0", "", "run-4")
        self.assertEqual((key, starts), ("rust-v3-linux-x86_64-abc-main-f0-run-4", ["rust-v3-linux-x86_64-abc-main-f0-"]))

    def test_a_run_replaces_the_build_it_started_from_and_a_fork_saves_once_a_day(self):
        self.assertEqual(ci_rust_cache.version(True, "9", 3 * 86400), "run-9")
        self.assertEqual(ci_rust_cache.version(False, "9", 3 * 86400 + 5), "3")
        new = "rust-v3-linux-x86_64-abc-pr-7-f0-run-9"
        caches = [{"id": number, "key": key} for number, key in enumerate((
            new, "rust-v3-linux-x86_64-abc-pr-7-f0-run-8", "rust-v3-linux-x86_64-abc-pr-7-e1-3",
            "rust-v3-linux-x86_64-abc-pr-70-f0-run-8", "rust-v3-linux-x86_64-abc-main-f0-run-8",
            "rust-v3-lint-linux-x86_64-abc-pr-7-f0-run-8", "rust-v3-windows-amd64-abc-pr-7-f0-run-8"))]
        self.assertEqual(ci_rust_cache.superseded(caches, new), [1, 2])
        # The save failed: the build before it is still the best one.
        self.assertEqual(ci_rust_cache.superseded(caches[1:], new), [])

    def test_only_a_folder_with_other_names_looks_new(self):
        # From the root of the checkout, as git names them.
        with tempfile.TemporaryDirectory() as root, chdir(root):
            files = [Path(*names) for names in (("same", "a"), ("same", "deep", "b"), ("grown", "c"))]
            for file in files:
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text("one")
            same, deep, grown = Path("same"), Path("same", "deep"), Path("grown")
            for folder in (same, deep, grown):
                os.utime(folder, ns=(10**18, 10**18))
            saved = json.loads(json.dumps(ci_rust_cache.folders(files)))
            files.append(grown / "d")
            files[-1].write_text("new")
            for folder in (same, deep, grown):
                os.utime(folder, ns=(2 * 10**18, 2 * 10**18))
            ci_rust_cache.folders(files, saved)
            self.assertEqual([folder.stat().st_mtime_ns for folder in (same, deep, grown)], [10**18, 10**18, 2 * 10**18])

    def test_only_a_changed_file_looks_new(self):
        with tempfile.TemporaryDirectory() as folder:
            same, changed = Path(folder, "same.rs"), Path(folder, "changed.rs")
            for path in (same, changed):
                path.write_text("one")
                os.utime(path, ns=(10**18, 10**18))
            saved = json.loads(json.dumps(ci_cache.timestamps([same, changed])))
            changed.write_text("two")
            for path in (same, changed):
                os.utime(path, ns=(2 * 10**18, 2 * 10**18))
            ci_cache.timestamps([same, changed], saved)
            self.assertEqual((same.stat().st_mtime_ns, changed.stat().st_mtime_ns), (10**18, 2 * 10**18))

    def test_programs_stay_out_and_what_compiling_needs_stays_in(self):
        with tempfile.TemporaryDirectory() as folder:
            debug = Path(folder)
            for name in ("deps", "build/crate-1"):
                (debug / name).mkdir(parents=True)
            kept = {"deps/libone.rlib", "deps/libmacro.so", "deps/one.d", "build/crate-1/build-script-build.exe"}
            left_out = {"trail.exe", "deps/test-1.exe", "deps/test-1.pdb", "deps/one.rcgu.o"}
            if os.name == "posix":
                left_out.add("deps/test-2")
            for name in kept | left_out:
                (debug / name).write_bytes(b"1234")
                (debug / name).chmod(0o755 if name in left_out else 0o644)
            self.assertEqual(ci_rust_cache.omit_products(debug), 4 * len(left_out))
            self.assertEqual({str(p.relative_to(debug).as_posix()) for p in debug.rglob("*") if p.is_file()}, kept)


if __name__ == "__main__":
    unittest.main()
