"""Exercise the Linux installer with local releases and an isolated home."""

import hashlib
import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch


INSTALLER = Path(__file__).with_name("install.sh")
SPEC = importlib.util.spec_from_file_location("package_cli", INSTALLER.with_name("package-cli.py"))
package_cli = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(package_cli)


@unittest.skipUnless(os.name == "posix", "requires a POSIX shell")
class LinuxInstallerTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.home = self.root / "test user"
        self.home.mkdir()
        self.link = self.home / ".local/bin/trail"
        self.library = self.home / ".local/lib/trail"
        self.releases = self.root / "releases"
        self.uname = self.root / "uname"
        self.uname.write_text('#!/bin/sh\ncase "$1" in -s) echo Linux;; -m) echo x86_64;; esac\n')
        self.uname.chmod(0o755)

    def package(self, version, *, latest=True, daemon=True):
        source = self.root / version
        source.mkdir()
        (source / "trail").write_text(
            '#!/bin/sh\n[ "$1" = --version ] || exit 1\n'
            f'echo "{version}" >> "$HOME/executed"\n'
            f'echo "trail {version} (protocol 1.0, build unknown)"\n'
        )
        (source / "traild").write_text(version)
        folder = source / "package/trail-linux-x86_64"
        runner = source / "runner"
        runner.mkdir()
        (runner / "runner.manifest.json").write_text("{}")
        (runner / "runner.apk").write_bytes(b"apk")
        with patch.object(package_cli, "RUNNER", runner):
            package_cli.assemble(folder, source)
        if not daemon:
            (folder / "traild").unlink()
        destination = self.releases / ("latest/download" if latest else f"download/v{version}")
        return package_cli.archive(folder, destination)

    def install(self, *, success=True, **settings):
        environment = {
            "HOME": str(self.home),
            "PATH": f"{self.root}:{os.environ['PATH']}",
            "TRAIL_RELEASES_URL": self.releases.as_uri(),
            **settings,
        }
        result = subprocess.run(["sh"], input=INSTALLER.read_text(), text=True, capture_output=True,
                                cwd=self.root, env=environment, timeout=10)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)

    def test_readme_command_does_not_run_a_failed_download(self):
        command = next(line for line in (INSTALLER.parent.parent / "README.md").read_text().splitlines()
                       if line.startswith("installer=$(curl"))
        curl = self.root / "curl"
        curl.write_text("""#!/bin/sh
echo 'touch "$HOME/ran"'
exit 22
""")
        curl.chmod(0o755)
        result = subprocess.run(["sh", "-c", command], timeout=10, cwd=self.root,
                                env={"HOME": str(self.home), "PATH": f"{self.root}:{os.environ['PATH']}"})
        self.assertEqual(result.returncode, 22)
        self.assertFalse((self.home / "ran").exists())

    def test_latest_and_pinned_versions_use_the_same_command_link(self):
        self.package("1.0.0")
        self.package("1.2.3", latest=False)
        for settings, version in [({}, "1.0.0"), ({"TRAIL_VERSION": "v1.2.3"}, "1.2.3")]:
            self.install(**settings)
            self.assertTrue(self.link.is_symlink())
            self.assertEqual(self.link.resolve(), (self.library / "trail").resolve())
            self.assertEqual((self.library / "traild").read_text(), version)
            self.assertEqual(self.link.read_bytes(), (self.root / version / "trail").read_bytes())

    def test_valid_checksum_for_a_different_file_never_runs_the_download(self):
        archive = self.package("1.0.0")
        checksum = archive.with_name(archive.name + ".sha256")
        checksum.write_text(f"{hashlib.sha256(b'').hexdigest()}  /dev/null\n")
        self.install(success=False)
        self.assertFalse((self.home / "executed").exists())
        self.assertFalse(self.library.exists())

    def test_missing_daemon_keeps_the_previous_installation(self):
        self.package("1.0.0")
        self.install()
        self.package("1.2.3", daemon=False)
        self.install(success=False)
        self.assertEqual(self.link.read_bytes(), (self.root / "1.0.0/trail").read_bytes())
        self.assertEqual((self.library / "traild").read_text(), "1.0.0")

    def test_failed_move_restores_the_old_directory(self):
        self.package("1.0.0")
        self.install()
        self.package("1.2.3")
        move = self.root / "mv"
        move.write_text('#!/bin/sh\ncase "$1" in */trail-linux-x86_64) exit 1;; esac\nexec /bin/mv "$@"\n')
        move.chmod(0o755)
        self.install(success=False)
        self.assertEqual(self.link.read_bytes(), (self.root / "1.0.0/trail").read_bytes())
        self.assertEqual((self.library / "traild").read_text(), "1.0.0")

    def test_wrong_version_in_a_pinned_package_is_refused(self):
        self.package("1.2.3", latest=False)
        (self.releases / "download/v1.2.3").rename(self.releases / "download/v1.2.4")
        self.install(success=False, TRAIL_VERSION="1.2.4")
        self.assertFalse(self.library.exists())

    def test_unrelated_directory_with_a_trail_file_is_not_replaced(self):
        self.package("1.0.0")
        self.library.mkdir(parents=True)
        other = self.library / "trail"
        other.write_text("another program")
        other.chmod(0o755)
        self.install(success=False)
        self.assertEqual(other.read_text(), "another program")
        self.assertFalse(self.link.is_symlink())

    def test_another_command_link_is_left_alone(self):
        self.package("1.0.0")
        self.link.parent.mkdir(parents=True)
        self.link.symlink_to(self.uname)
        self.install(success=False)
        self.assertEqual(self.link.readlink(), self.uname)
        self.assertFalse(self.library.exists())

    def test_http_is_refused_before_downloading(self):
        curl = self.root / "curl"
        curl.write_text('#!/bin/sh\ntouch "$HOME/request"\nexit 1\n')
        curl.chmod(0o755)
        self.install(success=False, TRAIL_RELEASES_URL="http://example.com/releases")
        self.assertFalse((self.home / "request").exists())


if __name__ == "__main__":
    unittest.main()
