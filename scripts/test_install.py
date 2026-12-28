"""Exercise the Linux installer with local releases and an isolated home."""

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch


INSTALLER = Path(__file__).with_name("install.sh")
SPEC = importlib.util.spec_from_file_location("package_cli", INSTALLER.with_name("package-cli.py"))
package_cli = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(package_cli)
ELF_X86_64 = b"\x7fELF\x02\x01\x01" + bytes(9) + b"\x03\x00\x3e\x00"


@unittest.skipUnless(os.name == "posix", "requires a POSIX shell")
class LinuxInstallerTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.home = self.root / "test úsér"
        self.home.mkdir()
        self.link = self.home / ".local/bin/trail"
        self.library = self.home / ".local/lib/trail"
        self.releases = self.root / "releases"
        # Keep an existing Trail on the host out of the test user's PATH.
        tools = self.root / "tools"
        tools.mkdir()
        self.path = f"{self.root}:{tools}"
        for name in ("sh", "curl", "tar", "gzip", "sha256sum", "awk", "sed", "od", "tr", "cmp", "cat", "grep", "readlink",
                     "mkdir", "mktemp", "mv", "ln", "rm", "touch", "flock", "python3", "perl", "wc"):
            if executable := shutil.which(name):
                (tools / name).symlink_to(executable)
        # Only the executable shell stub needs to look like ELF. Let the real od inspect
        # the daemon, malformed CLI samples and random bytes for generation IDs.
        self.tool("od", f"""#!/bin/sh
case "$5" in
  */trail)
    if grep -qx '#!/bin/sh' "$5"; then
      echo '{ELF_X86_64.hex(" ")}'
      exit 0
    fi
    ;;
esac
exec ./tools/od "$@"
""")
        if not (tools / "flock").exists():
            # macOS has flock(2), but doesn't ship the util-linux command.
            self.tool("flock", """#!/usr/bin/env python3
import fcntl
import sys
try:
    fcntl.flock(int(sys.argv[-1]), fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(1)
""")
        self.uname = self.root / "uname"
        self.uname.write_text('#!/bin/sh\ncase "$1" in -s) echo Linux;; -m) echo x86_64;; esac\n')
        self.uname.chmod(0o755)

    def tool(self, name, script):
        tool = self.root / name
        tool.write_text(script)
        tool.chmod(0o755)

    def package(self, version, *, latest=True, daemon=True, broken_apk=False, link=False, runner_manifest=None,
                wrong_arch=None):
        source = self.root / version
        source.mkdir()
        (source / "trail").write_text(
            '#!/bin/sh\n[ "$1" = --version ] || exit 1\n'
            f'echo "{version}" >> "$HOME/executed"\n'
            'printf "%s\\n" "$TRAIL_HOME" "$TRAIL_COMMAND_LINK_DIR" > "$HOME/check-paths"\n'
            f'echo "trail {version} (protocol 1.0, build unknown)"\n'
        )
        (source / "traild").write_bytes(ELF_X86_64 + version.encode())
        if wrong_arch:
            (source / wrong_arch).write_bytes(ELF_X86_64[:-2] + b"\xb7\x00")  # EM_AARCH64
        folder = source / "package/trail-linux-x86_64"
        runner = source / "runner"
        runner.mkdir()
        apk = "trail-runner-android.apk"
        manifest = {"formatVersion": 1, "apk": apk, "apkSHA256": hashlib.sha256(b"apk").hexdigest()}
        if runner_manifest is not None:
            manifest = runner_manifest | {"apkSHA256": manifest["apkSHA256"]}
        (runner / "trail-runner-android.manifest.json").write_text(json.dumps(manifest, indent=2))
        (runner / apk).write_bytes(b"damaged" if broken_apk else b"apk")
        with patch.object(package_cli, "RUNNER", runner):
            package_cli.assemble(folder, source)
        if not daemon:
            (folder / "traild").unlink()
        if link:
            (folder / "unexpected").symlink_to(self.home)
        destination = self.releases / ("latest/download" if latest else f"download/v{version}")
        return package_cli.archive(folder, destination)

    def install(self, *, success=True, **settings):
        environment = {
            "HOME": str(self.home),
            "PATH": self.path,
            "TRAIL_RELEASES_URL": self.releases.as_uri(),
            **settings,
        }
        result = subprocess.run(["sh"], input=INSTALLER.read_text(), text=True, capture_output=True,
                                cwd=self.root, env=environment, timeout=10)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return result

    def receipt(self):
        return json.loads((self.library / "installation.json").read_text())

    def assert_daemon(self, folder, version):
        self.assertEqual((folder / "traild").read_bytes(), ELF_X86_64 + version.encode())

    def test_the_documented_command_installs_nothing_from_a_failed_or_partial_download(self):
        command = next(line for line in (INSTALLER.parent.parent / "README.md").read_text().splitlines()
                       if line.startswith("curl ") and "install.sh" in line)
        script = INSTALLER.read_text()
        partial = self.root / "partial.sh"
        curl = self.root / "curl"
        curl.write_text(f"""#!/bin/sh
cat '{partial}'
exit 18
""")
        curl.chmod(0o755)
        before = sorted(self.home.rglob("*"))
        for text in ("", script[:len(script) // 2], script.removesuffix('main "$@"\n')):
            with self.subTest(length=len(text)):
                self.assertNotEqual(text, script)
                partial.write_text(text)
                subprocess.run(["sh", "-c", command], timeout=10, cwd=self.root, capture_output=True,
                               env={"HOME": str(self.home), "PATH": f"{self.root}:{os.environ['PATH']}"})
                self.assertEqual(sorted(self.home.rglob("*")), before)

    def test_the_documented_short_urls_match_the_installer_examples(self):
        for suffix, start in (("sh", "curl "), ("ps1", "irm ")):
            script = INSTALLER.with_suffix("." + suffix)
            example, = (line.removeprefix("#   ") for line in script.read_text().splitlines()
                        if line.startswith("#   " + start))
            self.assertIn(f"https://gettrail.dev/install.{suffix}", example)
            for name in ("README.md", "README.pt-BR.md", "README.zh-CN.md"):
                with self.subTest(name=name, suffix=suffix):
                    self.assertIn(example, (INSTALLER.parent.parent / name).read_text().splitlines())

    def test_latest_and_pinned_versions_use_the_same_command_link(self):
        first = self.package("1.0.0")
        second = self.package("1.2.3", latest=False)
        previous = None
        for settings, version, archive in [({}, "1.0.0", first), ({"TRAIL_VERSION": "v1.2.3"}, "1.2.3", second)]:
            self.install(**settings)
            receipt = self.receipt()
            active = receipt["active"]
            self.assertRegex(active, r"^[0-9a-f]{32}$")
            self.assertEqual(receipt, {
                "schemaVersion": 1, "source": "native", "version": version, "active": active,
                "archiveSha256": hashlib.sha256(archive.read_bytes()).hexdigest(),
                "cliRequested": True, "desktopRequested": False, "pathAdded": False, "previous": previous,
            })
            self.assertEqual(self.link.readlink(), self.library / "trail")
            self.assertEqual(self.link.resolve(), (self.library / "versions" / active / "trail").resolve())
            self.assert_daemon(self.library / "current", version)
            self.assertEqual(self.link.read_bytes(), (self.root / version / "trail").read_bytes())
            previous = active
        self.assert_daemon(self.library / "versions" / receipt["previous"], "1.0.0")

    def test_reinstall_does_not_rotate_an_intact_generation_and_repairs_damage(self):
        self.package("1.0.0")
        self.install()
        original = self.receipt()
        self.install()
        self.assertEqual(self.receipt(), original)
        (self.library / "current/traild").unlink()
        self.install()
        self.assertNotEqual(self.receipt()["active"], original["active"])
        self.assert_daemon(self.library / "current", "1.0.0")

    def test_downgrade_requires_an_explicit_version(self):
        self.package("1.10.0")
        self.install()
        current = self.receipt()
        older = self.package("1.9.1")
        self.install(success=False)
        self.assertEqual(self.receipt(), current)
        shutil.copytree(older.parent, self.releases / "download/v1.9.1")
        self.install(TRAIL_VERSION="1.9.1")
        self.assertEqual(self.receipt()["version"], "1.9.1")

    def test_invalid_pins_fail_before_download(self):
        self.tool("curl", '#!/bin/sh\ntouch "$HOME/request"\nexit 1\n')
        for version in ("v", "1..1", "1.2", "1.2.3.4", "01.2.3", "1.02.3", "1.2.03", "1.2.18446744073709551616"):
            with self.subTest(version=version):
                self.install(success=False, TRAIL_VERSION=version)
                self.assertFalse((self.home / "request").exists())
        for pin in ("", "f" * 63, "f" * 65, "g" * 64, "\n" * 64):
            with self.subTest(pin=pin):
                self.install(success=False, TRAIL_ARCHIVE_SHA256=pin)
                self.assertFalse((self.home / "request").exists())

    def test_trusted_archive_hash_must_match_even_with_a_valid_checksum_file(self):
        archive = self.package("1.2.3")
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        result = self.install(success=False, TRAIL_ARCHIVE_SHA256="0" * 64)
        self.assertIn("TRAIL_ARCHIVE_SHA256", result.stderr)
        self.assertFalse((self.home / "executed").exists())
        self.assertFalse(self.library.exists())
        self.install(TRAIL_ARCHIVE_SHA256=digest.upper())
        self.assertEqual(self.receipt()["archiveSha256"], digest)

    def test_version_check_isolates_trail_home_and_command_link(self):
        self.package("1.2.3")
        self.install(TRAIL_HOME=str(self.home / "data"), TRAIL_COMMAND_LINK_DIR=str(self.link.parent))
        data, links = map(Path, (self.home / "check-paths").read_text().splitlines())
        self.assertEqual(data.parent, links.parent)
        self.assertEqual(data.parent.parent, self.library.parent)
        self.assertFalse(data.parent.exists())

    def test_invalid_home_is_refused_before_creating_directories(self):
        self.tool("mkdir", "#!/bin/sh\ntouch attempted\nexit 1\n")
        for home in ("", ".", "relative"):
            with self.subTest(home=home):
                self.assertIn("HOME", self.install(success=False, HOME=home).stderr)
                self.assertFalse((self.root / "attempted").exists())

    def test_wrong_elf_architecture_is_refused_before_the_version_check(self):
        for binary, version in [("trail", "1.0.0"), ("traild", "1.2.3")]:
            with self.subTest(binary=binary):
                self.package(version, wrong_arch=binary)
                result = self.install(success=False)
                self.assertIn(f"{binary} is not an x86_64 Linux executable", result.stderr)
                self.assertFalse((self.home / "executed").exists())
                self.assertFalse(self.library.exists())

    def test_https_resolves_latest_once_and_fetches_both_files_from_that_tag(self):
        archive = self.package("1.2.3", latest=False)
        self.tool("curl", """#!/usr/bin/env python3
import pathlib
import shutil
import sys
args = sys.argv
assert args[args.index("--proto") + 1] == args[args.index("--proto-redir") + 1] == "=https"
url = args[-1]
with open("requests", "a") as out:
    print(url, file=out)
if "--head" in args:
    print("https://example.com/releases/tag/v1.2.3", end="")
else:
    shutil.copyfile(pathlib.Path(url.removeprefix("https://example.com/")), args[args.index("-o") + 1])
""")
        base = "https://example.com/releases"
        self.install(TRAIL_RELEASES_URL=base)
        self.assertEqual((self.root / "requests").read_text().splitlines(), [
            f"{base}/latest", f"{base}/download/v1.2.3/{archive.name}", f"{base}/download/v1.2.3/{archive.name}.sha256",
        ])

    def test_an_installer_already_holding_the_lock_is_left_alone(self):
        import fcntl

        self.package("1.0.0")
        self.library.parent.mkdir(parents=True)
        with (self.library.parent / ".trail-install.lock").open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.assertIn("Another Trail installer", self.install(success=False).stderr)
            self.assertFalse(self.library.exists())
        self.install()

    def test_another_command_on_path_is_not_run_or_shadowed(self):
        self.package("1.0.0")
        self.tool("trail", '#!/bin/sh\ntouch "$HOME/foreign"\n')
        result = self.install()
        self.assertIn("Another trail command", result.stdout)
        self.assertFalse((self.home / "foreign").exists())
        self.assertFalse(self.link.is_symlink())
        self.assertEqual(self.receipt()["version"], "1.0.0")

    def test_update_warns_if_another_command_has_taken_precedence(self):
        self.package("1.0.0")
        self.install()
        self.tool("trail", '#!/bin/sh\ntouch "$HOME/foreign"\n')
        self.package("1.0.1")
        result = self.install(PATH=f"{self.path}:{self.link.parent}")
        self.assertIn("Another trail command", result.stdout)
        self.assertNotIn("Run trail doctor", result.stdout)
        self.assertFalse((self.home / "foreign").exists())
        self.assertEqual(self.link.readlink(), self.library / "trail")
        self.assertEqual(self.receipt()["version"], "1.0.1")

    def test_a_link_in_the_archive_is_refused_before_running_the_command(self):
        self.package("1.0.0", link=True)
        self.install(success=False)
        self.assertFalse((self.home / "executed").exists())

    def test_a_runner_that_disagrees_with_its_manifest_is_not_installed(self):
        self.package("1.0.0", broken_apk=True)
        self.assertIn("Android Runner", self.install(success=False).stderr)
        self.assertFalse((self.home / "executed").exists())

    def test_runner_requires_a_known_manifest_format_and_apk_name(self):
        for version, manifest in [("1.0.0", {"apk": "trail-runner-android.apk"}),
                                  ("1.0.1", {"formatVersion": 1, "apk": "other.apk"})]:
            with self.subTest(manifest=manifest):
                self.package(version, runner_manifest=manifest)
                self.assertIn("Android Runner manifest", self.install(success=False).stderr)
                self.assertFalse((self.home / "executed").exists())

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
        self.assert_daemon(self.library / "current", "1.0.0")

    def test_failed_activation_keeps_the_old_directory_and_can_be_retried(self):
        self.package("1.0.0")
        self.install()
        original = self.receipt()
        self.package("1.2.3")
        self.tool("mv", '#!/bin/sh\ncase "$2" in */current) exit 1;; esac\nexec /bin/mv "$@"\n')
        self.install(success=False)
        self.assertEqual(self.receipt(), original)
        self.assertEqual([p.name for p in (self.library / "versions").iterdir()], [original["active"]])
        self.assertEqual(self.link.read_bytes(), (self.root / "1.0.0/trail").read_bytes())
        self.assert_daemon(self.library / "current", "1.0.0")
        (self.root / "mv").unlink()
        self.install()
        self.assertEqual(self.receipt()["previous"], original["active"])

    def test_interruption_after_switch_keeps_both_complete_generations(self):
        self.package("1.0.0")
        self.install()
        first = self.receipt()["active"]
        self.package("1.2.3")
        self.tool("mv", '#!/bin/sh\ncase "$2" in */current) /bin/mv "$@"; exit 1;; esac\nexec /bin/mv "$@"\n')
        self.install(success=False)
        self.assertEqual(self.receipt()["previous"], first)
        self.assert_daemon(self.library / "versions" / first, "1.0.0")
        self.assert_daemon(self.library / "current", "1.2.3")

    def test_out_of_root_selector_is_never_followed(self):
        self.package("1.0.0")
        self.install()
        selector = self.library / "current"
        selector.unlink()
        selector.symlink_to(self.root)
        self.install(success=False)
        self.assertEqual(selector.readlink(), self.root)

    def test_invalid_receipt_never_establishes_ownership(self):
        self.package("1.0.0")
        self.install()
        original = self.receipt()
        receipt = self.library / "installation.json"
        self.package("1.0.1")
        changes = [
            {"schemaVersion": 2}, {"source": "other"}, {"version": "01.0.0"}, {"active": "../other"},
            {"archiveSha256": "A" * 64}, {"archiveSha256": "0" * 63}, {"previous": original["active"]},
            {"previous": "unknown"}, {"cliRequested": "true"}, {"cliRequested": False},
            {"desktopRequested": 0}, {"pathAdded": None}, {"extra": "unexpected"},
        ]
        invalid = [json.dumps(original | change, indent=2) for change in changes]
        invalid.extend([
            json.dumps({k: v for k, v in original.items() if k != "pathAdded"}),
            json.dumps(original)[:-1] + ', "source": "native"}',
            json.dumps(original) + " " * 16384,
            json.dumps(original)[:-1],
        ])
        for index, contents in enumerate(invalid):
            with self.subTest(index=index):
                receipt.write_text(contents)
                result = self.install(success=False)
                self.assertIn("not a managed Trail installation", result.stderr)
                self.assertEqual(receipt.read_text(), contents)
                self.assertEqual((self.library / "current").readlink(), Path("versions") / original["active"])
        self.assertEqual((self.home / "executed").read_text(), "1.0.0\n")

    def test_compact_desktop_receipt_without_previous_can_add_the_cli(self):
        self.package("1.0.0")
        self.install()
        original = self.receipt()
        original.pop("previous")
        original.update(cliRequested=False, desktopRequested=True)
        (self.library / "installation.json").write_text(json.dumps(original, separators=(",", ":")))
        self.link.unlink()
        self.install()
        receipt = self.receipt()
        self.assertTrue(receipt["cliRequested"])
        self.assertTrue(receipt["desktopRequested"])
        self.assertEqual(receipt["previous"], original["active"])
        self.assertTrue(self.link.is_symlink())

    def test_an_update_preserves_the_desktop_component_and_other_files(self):
        self.package("1.0.0")
        self.install()
        receipt = self.library / "installation.json"
        receipt.write_text(receipt.read_text().replace('"desktopRequested": false', '"desktopRequested": true'))
        other = self.library / "other"
        other.write_text("owned by another installer")
        self.package("1.0.1")
        self.install()
        self.assertTrue(self.receipt()["desktopRequested"])
        self.assertEqual(other.read_text(), "owned by another installer")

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
