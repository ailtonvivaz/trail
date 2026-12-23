"""Trail Remote ships only the real app: one app target, no debug or sample text in its catalog."""

import json
import re
import unittest
from pathlib import Path

REMOTE = Path(__file__).resolve().parent.parent / "Apps" / "TrailRemote"


class RemoteReleaseContentTests(unittest.TestCase):
    def test_catalog_has_no_debug_or_sample_keys(self):
        catalog = json.loads((REMOTE / "Resources" / "Localizable.xcstrings").read_text(encoding="utf-8"))
        self.assertEqual([key for key in catalog["strings"] if key.startswith(("debug.", "sample."))], [])

    def test_catalog_has_no_debug_state_names(self):
        """A DEBUG state `case name` must not be named by a `scenario.name` key; the other `scenario.*` keys are the product's."""
        store = (REMOTE / "Sources" / "Model" / "RemoteStore.swift").read_text(encoding="utf-8")
        states = store.split("enum Scenario: String", 1)[1].split("var id: String", 1)[0]
        cases = re.findall(r"^\s+case (\w+)$", states, flags=re.MULTILINE)
        self.assertIn("pairingFound", cases)
        catalog = json.loads((REMOTE / "Resources" / "Localizable.xcstrings").read_text(encoding="utf-8"))
        self.assertEqual([name for name in cases if f"scenario.{name}" in catalog["strings"]], [])

    def test_project_has_one_app_target(self):
        project = (REMOTE / "project.yml").read_text(encoding="utf-8")
        targets = re.split(r"^targets:\n", project, flags=re.MULTILINE)[1]
        targets = re.split(r"^\S", targets, flags=re.MULTILINE)[0]
        blocks = re.split(r"^  (?=[^\s#])", targets, flags=re.MULTILINE)[1:]
        apps = [block.split(":")[0] for block in blocks if re.search(r"^    type: application\b", block, re.MULTILINE)]
        self.assertEqual(apps, ["TrailRemote"])


if __name__ == "__main__":
    unittest.main()
