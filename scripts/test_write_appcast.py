import os
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

SCRIPT = Path(__file__).with_name("write-appcast.sh")
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


def run(notes: str | None, **extra):
    with tempfile.TemporaryDirectory() as tmp:
        out = Path(tmp) / "appcast.xml"
        env = dict(os.environ, VERSION="0.3.1", REPOSITORY="owner/trail", MINIMUM_SYSTEM="26.3",
                   ATTRIBUTES='sparkle:edSignature="sig" length="12"', NOTES_FILE=str(Path(tmp) / "notes.md"),
                   PUB_DATE="Mon, 01 Jan 2029 00:00:00 +0000")
        if notes is not None:
            Path(env["NOTES_FILE"]).write_text(notes)
        env.update(extra)
        result = subprocess.run([str(SCRIPT), str(out)], env=env, capture_output=True, text=True)
        return result, (out.read_text() if out.exists() else None)


class WriteAppcastTests(unittest.TestCase):
    def test_item_carries_the_notes_as_markdown(self):
        notes = "## Fixed\n\n- Updating Trail replaces it. <b>& more</b>\n"
        result, xml = run(notes)
        self.assertEqual(result.returncode, 0, result.stderr)
        item = ET.fromstring(xml).find("channel/item")
        description = item.find("description")
        self.assertEqual(description.get(SPARKLE + "format"), "markdown")
        self.assertEqual(description.text.strip(), notes.strip())
        self.assertEqual(item.find(SPARKLE + "version").text, "0.3.1")
        enclosure = item.find("enclosure")
        self.assertEqual(enclosure.get("url"), "https://github.com/owner/trail/releases/download/v0.3.1/Trail-0.3.1.dmg")
        self.assertEqual(enclosure.get(SPARKLE + "edSignature"), "sig")

    def test_missing_or_empty_notes_fail(self):
        self.assertNotEqual(run(None)[0].returncode, 0)
        self.assertNotEqual(run("")[0].returncode, 0)

    def test_cdata_terminator_in_notes_fails(self):
        result, _ = run("bad ]]> notes")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("]]>", result.stderr)


if __name__ == "__main__":
    unittest.main()
