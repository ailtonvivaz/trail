import json
import os
from pathlib import Path
import tempfile
import unittest

import ci_cache
import ci_rust_cache


class RustCacheTests(unittest.TestCase):
    def test_a_pull_request_starts_from_its_last_build_then_from_main(self):
        day = 86400
        key, pull_request, main = ci_rust_cache.keys("linux-x86_64", "abc", "7", 3 * day)
        self.assertEqual(key, "rust-v1-linux-x86_64-abc-pr-7-3")
        self.assertTrue(key.startswith(pull_request))
        self.assertFalse(key.startswith(main))
        # Request 7 never takes the build of request 70.
        self.assertFalse(ci_rust_cache.keys("linux-x86_64", "abc", "70", 0)[0].startswith(pull_request))
        key, _, main = ci_rust_cache.keys("linux-x86_64", "abc", "", 4 * day)
        self.assertEqual(key, main + "4")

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
