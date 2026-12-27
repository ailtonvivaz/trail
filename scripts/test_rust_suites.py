"""Every test file of a crate is in the program that runs them: one left out would never run, silently."""

from pathlib import Path
import re
import tomllib
import unittest

CRATES = Path(__file__).resolve().parent.parent / "rust" / "crates"


def forgotten(tests, programs):
    """The files and folders of `tests` that no program of the crate reaches."""
    suite = (tests / "suite.rs").read_text(encoding="utf-8")
    listed = set(re.findall(r"^mod (\w+);", suite, re.M))
    listed |= {Path(path).name for path in re.findall(r'^#\[path = "([^"]+)"\]', suite, re.M)}
    present = {file.stem for file in tests.glob("*.rs")} | {main.parent.name for main in tests.glob("*/main.rs")}
    return present - listed - programs


class RustSuitesTests(unittest.TestCase):
    def test_every_test_file_is_in_its_crates_suite(self):
        for manifest in sorted(CRATES.glob("*/Cargo.toml")):
            crate = tomllib.loads(manifest.read_text(encoding="utf-8"))
            tests = manifest.parent / "tests"
            with self.subTest(crate=manifest.parent.name):
                if crate["package"].get("autotests", True):
                    # Cargo finds the files by itself; a second one would link the crate twice.
                    found = [*tests.glob("*.rs"), *tests.glob("*/main.rs")]
                    self.assertLessEqual(len(found), 1, "gather them in tests/suite.rs")
                else:
                    programs = {program["name"] for program in crate["test"]}
                    self.assertEqual(forgotten(tests, programs), set(), "missing from tests/suite.rs")


if __name__ == "__main__":
    unittest.main()
