import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest import mock

import ci_rust_tests as tests


def crate(folder, *uses, support=False):
    return {"folder": folder, "uses": set(uses), "support": support}


CRATES = {
    "base": crate("base"),
    "session": crate("session", "base", support=True),
    "tools": crate("tools", "session"),
    "cli": crate("cli", "tools"),
    "sound": crate("sound"),
    "trail-icons": crate("trail-icons"),
    "web": crate("web", "trail-icons"),
}
BEFORE = {f"rust/crates/{name}/src/lib.rs": "one" for name in CRATES} | {
    "Contracts/openapi.yaml": "one", "rust/AGENTS.md": "one", "Apps/TrailDesktop/Sources/App.swift": "one",
    "Sources/Client/TrailClient/Client.swift": "one"}


class RustTestSelectionTests(unittest.TestCase):
    def affected(self, *changed):
        return tests.affected(CRATES, BEFORE, BEFORE | dict.fromkeys(changed, "two"))[0]

    def test_a_change_reaches_every_crate_that_uses_it(self):
        self.assertEqual(self.affected("rust/crates/tools/src/lib.rs"), {"tools", "cli"})
        self.assertEqual(self.affected("rust/crates/base/src/lib.rs"), {"base", "session", "tools", "cli"})
        self.assertEqual(self.affected("rust/crates/sound/tests/new.rs"), {"sound"})
        without = {path: value for path, value in BEFORE.items() if "/sound/" not in path}
        self.assertEqual(tests.affected(CRATES, BEFORE, without)[0], {"sound"})

    def test_what_no_crate_owns_tests_everything(self):
        for path in ("Contracts/openapi.yaml", "rust/Cargo.lock", "rust/crates/gone/src/lib.rs", "skills/trail/SKILL.md",
                     "native/TrailIDevice/src/lib.rs", "Tests/Fixtures/one.json", "Tests/Support/pairing-sas-vectors.json",
                     "Sources/Media/TrailMedia/Fold.swift", "ios/TrailHooks/hook.m", "android/Protocol/runner-protocol.yaml",
                     "scripts/ci_rust_tests.py", ".github/workflows/ci.yml", "VERSION"):
            with self.subTest(path=path):
                self.assertIsNone(self.affected(path))
        self.assertIsNone(tests.affected(CRATES, None, BEFORE)[0])

    def test_drawings_test_the_generator_and_its_consumers_even_when_removed(self):
        path = "Design/Icons/usb.svg"
        expected = {"trail-icons", "web"}
        self.assertEqual(self.affected(path), expected)
        self.assertEqual(tests.affected(CRATES, BEFORE | {path: "one"}, BEFORE)[0], expected)
        self.assertEqual(self.affected("rust/crates/trail-icons/src/apple.rs"), expected)
        self.assertEqual(self.affected(path, "rust/crates/sound/src/lib.rs"), expected | {"sound"})
        without_generator = {name: crate for name, crate in CRATES.items() if name != "trail-icons"}
        self.assertIsNone(tests.affected(without_generator, BEFORE, BEFORE | {path: "one"})[0])

    def test_what_rust_never_reads_tests_nothing(self):
        self.assertEqual(self.affected(), set())
        self.assertEqual(self.affected("rust/AGENTS.md", "Apps/TrailDesktop/Sources/App.swift",
                                       "Sources/Client/TrailClient/Client.swift", "README.md", "Design/Icons/README.md",
                                       "scripts/build-icons.sh", "Plugins/TrailIconsPlugin/plugin.swift"), set())

    def test_the_test_support_a_crate_uses_comes_along(self):
        self.assertEqual(tests.arguments(CRATES, {"cli"}),
                         ["-p", "cli", "-p", "session", "--features", "session/testing"])
        self.assertEqual(tests.arguments(CRATES, {"sound"}), ["-p", "sound"])
        self.assertEqual(tests.arguments(CRATES, None), ["--workspace"])
        self.assertEqual(tests.arguments(CRATES, set(CRATES)), ["--workspace"])

    def test_only_a_passed_run_moves_the_record(self):
        with tempfile.TemporaryDirectory() as folder:
            record = Path(folder, "ci-tested.json")
            record.write_text(json.dumps(BEFORE), encoding="utf-8")
            now = BEFORE | {"rust/crates/sound/src/lib.rs": "two"}
            environment = {"EVERYTHING": "false", "GITHUB_STEP_SUMMARY": str(Path(folder, "summary"))}
            with mock.patch.object(tests, "PASSED", record), mock.patch.object(tests, "members", lambda: CRATES), \
                    mock.patch.object(tests, "inputs", list), mock.patch.object(tests, "signatures", lambda _: now), \
                    mock.patch.dict(os.environ, environment), mock.patch.object(tests.subprocess, "run") as run, \
                    mock.patch("builtins.print"):
                run.return_value.returncode = 101
                with self.assertRaises(SystemExit) as failure:
                    tests.main()
                self.assertEqual(failure.exception.code, 101)
                self.assertEqual(json.loads(record.read_text(encoding="utf-8")), BEFORE)
                run.return_value.returncode = 0
                tests.main()
                self.assertEqual(json.loads(record.read_text(encoding="utf-8")), now)
                run.reset_mock()
                tests.main()
                run.assert_not_called()
                os.environ["EVERYTHING"] = "true"
                tests.main()
                self.assertIn("--workspace", run.call_args.args[0])


if __name__ == "__main__":
    unittest.main()
