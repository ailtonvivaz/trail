"""Checks that the committed icons are the ones scripts/generate-icons.swift makes from Design/Icons, on any system."""

import hashlib
import json
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
ICONS = ROOT / "Design/Icons"
GENERATED = ICONS / "Generated"
FIX = "run `swift scripts/generate-icons.swift` on a Mac and commit the result"


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else None


class IconTests(unittest.TestCase):
    maxDiff = None

    def setUp(self):
        self.manifest = json.loads((GENERATED / "manifest.json").read_text())

    def test_generated_from_the_current_drawings(self):
        expected = [ROOT / "scripts/generate-icons.swift", *ICONS.glob("*.svg")]
        current = {path.relative_to(ROOT).as_posix(): digest(path) for path in expected}
        self.assertEqual(self.manifest["sources"], current, f"a drawing or the generator changed: {FIX}")

    def test_generated_files_are_not_edited_by_hand(self):
        files = [path for path in GENERATED.rglob("*") if path.is_file() and path.name not in ("manifest.json", ".DS_Store")]
        current = {path.relative_to(ROOT).as_posix(): digest(path) for path in files}
        self.assertEqual(self.manifest["generated"], current, f"a generated file changed: {FIX}")


if __name__ == "__main__":
    unittest.main()
