"""Trail Mobile ships only the real app, and keeps reading what an installed copy saved."""

import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MOBILE = ROOT / "Apps" / "TrailMobile"


class MobileReleaseContentTests(unittest.TestCase):
    def test_catalog_has_no_debug_or_sample_keys(self):
        catalog = json.loads((MOBILE / "Resources" / "Localizable.xcstrings").read_text(encoding="utf-8"))
        self.assertEqual([key for key in catalog["strings"] if key.startswith(("debug.", "sample."))], [])

    def test_catalog_has_no_debug_state_names(self):
        """A DEBUG state `case name` must not be named by a `scenario.name` key; the other `scenario.*` keys are the product's."""
        store = (MOBILE / "Sources" / "Model" / "MobileStore.swift").read_text(encoding="utf-8")
        states = store.split("enum Scenario: String", 1)[1].split("var id: String", 1)[0]
        cases = re.findall(r"^\s+case (\w+)$", states, flags=re.MULTILINE)
        self.assertIn("pairingFound", cases)
        catalog = json.loads((MOBILE / "Resources" / "Localizable.xcstrings").read_text(encoding="utf-8"))
        self.assertEqual([name for name in cases if f"scenario.{name}" in catalog["strings"]], [])

    def test_project_has_one_app_target(self):
        project = (MOBILE / "project.yml").read_text(encoding="utf-8")
        targets = re.split(r"^targets:\n", project, flags=re.MULTILINE)[1]
        targets = re.split(r"^\S", targets, flags=re.MULTILINE)[0]
        blocks = re.split(r"^  (?=[^\s#])", targets, flags=re.MULTILINE)[1:]
        apps = [block.split(":")[0] for block in blocks if re.search(r"^    type: application\b", block, re.MULTILINE)]
        self.assertEqual(apps, ["TrailMobile"])

    def test_what_an_installed_app_saved_is_still_found(self):
        """These name data already on the iPhone or iPad. A new name would drop the paired Macs or the settings."""
        sources = {
            MOBILE / "Sources" / "Model" / "MobileStore.swift": (
                '"TrailRemoteLocalNetworkAsked"', '"TrailRemotePictureInPicture"', '"TrailRemoteHaptics"',
                'DeviceFrameLibrary.persistent(appFolder: "TrailRemote")',
                'DeviceModelLibrary.persistent(appFolder: "TrailRemote")',
            ),
            MOBILE / "Sources" / "Remote" / "DeviceKey.swift": ('"app.vivaz.trail.remote.client-key"',),
            ROOT / "Sources" / "Client" / "TrailClient" / "Hosts" / "KeychainHostStore.swift": (
                '"app.vivaz.trail.remote.paired-mac"', '"Trail Remote client certificate"',
            ),
        }
        for path, names in sources.items():
            text = path.read_text(encoding="utf-8")
            for name in names:
                with self.subTest(name=name):
                    self.assertIn(name, text)


if __name__ == "__main__":
    unittest.main()
