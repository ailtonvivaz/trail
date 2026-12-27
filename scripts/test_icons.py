"""Checks that the committed icons are the ones scripts/generate-icons.swift makes from Design/Icons, on any system."""

import hashlib
import json
import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
ICONS = ROOT / "Design/Icons"
GENERATED = ICONS / "Generated"
FIX = "run `swift scripts/generate-icons.swift` on a Mac and commit the result"


def attribute(path, name):
    found = re.search(rf'\s{name}="([^"]*)"', path)
    return found[1] if found else None


def box(d):
    numbers = [float(number) for number in re.findall(r"-?\d+(?:\.\d+)?", d)]
    return min(numbers[::2]), min(numbers[1::2]), max(numbers[::2]), max(numbers[1::2])


def inside(part, surface):
    return part[0] >= surface[0] and part[1] >= surface[1] and part[2] <= surface[2] and part[3] <= surface[3]


def lost_parts(svg):
    """Parts painted in the color of the surface they sit on. In multicolor the surface is opaque, so they disappear."""
    surfaces, lost = [], []
    for path in re.findall(r"<path[^>]*/>", svg):
        role, color, d = (attribute(path, name) for name in ("data-role", "data-color", "d"))
        if role == "screen":
            surfaces.append((color, d))
        elif role in ("line", "solid"):
            # The outline of the surface itself may share its color.
            lost += [d for tint, area in surfaces if tint == color and area != d and inside(box(d), box(area))]
    return lost


def digest(path):
    # A Windows checkout may turn the line ends of these text files into CRLF.
    return hashlib.sha256(path.read_bytes().replace(b"\r\n", b"\n")).hexdigest() if path.is_file() else None


class IconTests(unittest.TestCase):
    maxDiff = None

    def setUp(self):
        manifest = json.loads((GENERATED / "manifest.json").read_text())
        self.manifest = {part: {path: value for value, path in (line.split("  ", 1) for line in lines)} for part, lines in manifest.items()}

    def test_generated_from_the_current_drawings(self):
        expected = [ROOT / "scripts/generate-icons.swift", *ICONS.glob("*.svg")]
        current = {path.relative_to(ROOT).as_posix(): digest(path) for path in expected}
        self.assertEqual(self.manifest["sources"], current, f"a drawing or the generator changed: {FIX}")

    def test_no_part_has_the_color_of_the_surface_under_it(self):
        lost = {path.name: parts for path in sorted(ICONS.glob("*.svg")) if (parts := lost_parts(path.read_text()))}
        self.assertEqual(lost, {}, "use another data-color, such as label")

    def test_generated_files_are_not_edited_by_hand(self):
        files = [path for path in GENERATED.rglob("*") if path.is_file() and path.name not in ("manifest.json", ".DS_Store")]
        current = {path.relative_to(ROOT).as_posix(): digest(path) for path in files}
        self.assertEqual(self.manifest["generated"], current, f"a generated file changed: {FIX}")


if __name__ == "__main__":
    unittest.main()
