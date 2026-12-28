import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("publish-draft.sh")
COMMIT = "a" * 40
# Answers from the files of its folder and writes down what it was asked to publish.
GH = """#!/usr/bin/env bash
state="$(dirname "$0")"
case "$1 $2" in
  "release view") cat "$state/view" ;;
  "release download") while [[ "$1" != --dir ]]; do shift; done; cp "$state"/assets/* "$2" ;;
  "release edit") echo "$*" >> "$state/published" ;;
  *contents/scripts/*)
    [[ "$2" == *"?ref=$(cut -d' ' -f2 "$state/view")" ]] || exit 1
    name="${2##*/}"
    printf '%s' "${name%%[?]*}" ;;
  *compare*) cat "$state/place" ;;
  *pulls*) cat "$state/requests" ;;
  *runs*) [[ "$2" == *"head_sha=$(cut -d' ' -f2 "$state/view")"* ]] && cat "$state/passed" ;;
esac
"""


@unittest.skipIf(os.name == "nt" and not os.getenv("MSYSTEM"), "needs a POSIX shell")
class PublishDraftTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.state = Path(folder.name)
        assets = self.state / "assets"
        assets.mkdir()
        self.write("gh", GH)
        (self.state / "gh").chmod(0o755)
        for name, value in {"view": f"true {COMMIT}", "place": "behind", "requests": "0", "passed": "1"}.items():
            self.write(name, value + "\n")
        for name in ("Trail-1.2.3.dmg", "trail-linux-x86_64.tar.gz", "trail-windows-x86_64.zip"):
            self.write(f"assets/{name}", name)
            digest = hashlib.sha256(name.encode()).hexdigest()
            self.write(f"assets/{name}.sha256", f"{digest}  {name}\n")
        for name in ("Trail-1.2.3-dSYMs.zip", "install.sh", "install.ps1"):
            self.write(f"assets/{name}", name)
        shutil.copy(assets / "Trail-1.2.3.dmg", assets / "Trail.dmg")
        self.write("assets/appcast.xml", "<sparkle:version>1.2.3</sparkle:version> length=\"15\"")

    def write(self, name, text):
        (self.state / name).write_bytes(text.encode())

    def publish(self):
        environment = os.environ | {
            "PATH": str(self.state) + os.pathsep + os.environ["PATH"], "VERSION": "1.2.3", "REPOSITORY": "owner/name",
            "GITHUB_OUTPUT": str(self.state / "output")}
        shell = shutil.which("bash")
        result = subprocess.run([shell, str(SCRIPT), str(self.state / "files")], env=environment, capture_output=True,
                                text=True)
        published = self.state / "published"
        return result, published.read_text() if published.exists() else ""

    def refused(self, reason):
        result, published = self.publish()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(reason, result.stderr + result.stdout)
        self.assertEqual(published, "")

    def test_the_files_that_were_tried_become_public_on_their_commit(self):
        result, published = self.publish()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(published, f"release edit v1.2.3 --repo owner/name --draft=false --latest --target {COMMIT}\n")
        digest = hashlib.sha256(b"Trail-1.2.3.dmg").hexdigest()
        self.assertEqual((self.state / "output").read_text(), f"sha256={digest}\n")

    def test_a_commit_ci_did_not_pass_is_refused(self):
        self.write("passed", "0\n")
        self.refused("CI has not passed")

    def test_only_code_of_main_or_of_a_pull_request_to_it(self):
        self.write("place", "diverged\n")
        self.refused("nor in a pull request")
        self.write("requests", "1\n")
        self.assertEqual(self.publish()[0].returncode, 0)

    def test_a_missing_or_changed_file_is_refused(self):
        self.write("assets/trail-windows-x86_64.zip", "another")
        self.refused("trail-windows-x86_64.zip: FAILED")
        (self.state / "assets/install.ps1").unlink()
        shutil.rmtree(self.state / "files")
        self.refused("has no install.ps1")

    def test_checksum_for_another_asset_cannot_replace_the_package_checksum(self):
        assets = self.state / "assets"
        shutil.copy(assets / "Trail-1.2.3.dmg.sha256", assets / "trail-linux-x86_64.tar.gz.sha256")
        self.refused("trail-linux-x86_64.tar.gz: FAILED")

    def test_a_replaced_installer_prevents_publication(self):
        for name in ("install.sh", "install.ps1"):
            with self.subTest(name=name):
                self.write(f"assets/{name}", name + "\n")
                self.refused(f"{name} does not match the source at {COMMIT}")
                self.write(f"assets/{name}", name)

    def test_the_update_file_must_be_of_this_version_and_dmg(self):
        self.write("assets/appcast.xml", "<sparkle:version>1.2.2</sparkle:version> length=\"15\"")
        self.refused("not of 1.2.3")
        self.write("assets/appcast.xml", "<sparkle:version>1.2.3</sparkle:version> length=\"16\"")
        self.refused("not of this DMG")

    def test_a_public_version_is_left_as_it_is(self):
        self.write("view", f"false {COMMIT}\n")
        result, published = self.publish()
        self.assertEqual((result.returncode, published), (0, ""), result.stderr)
        self.assertTrue((self.state / "output").read_text().startswith("sha256="))


if __name__ == "__main__":
    unittest.main()
