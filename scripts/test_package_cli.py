import hashlib
import importlib.util
from pathlib import Path
import tarfile
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

SPEC = importlib.util.spec_from_file_location("package_cli", Path(__file__).with_name("package-cli.py"))
package_cli = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(package_cli)


class PackageTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.binaries = self.root / "release"
        self.runner = self.root / "runner"
        for folder in (self.binaries, self.runner):
            folder.mkdir()
        for command in ("trail", "traild", "trail.exe", "traild.exe", "trail-launcher.exe"):
            (self.binaries / command).write_bytes(command.encode())
        (self.runner / "trail-runner-android.manifest.json").write_text("{}")
        (self.runner / "trail-runner-android.apk").write_bytes(b"apk")
        (self.runner / "unrelated.txt").write_text("Must stay out of the package")

    def assembled(self, name, windows=False):
        folder = self.root / name
        with patch.object(package_cli, "RUNNER", self.runner):
            package_cli.assemble(folder, self.binaries, windows)
        return folder

    def test_names_have_the_system_and_the_machine(self):
        self.assertEqual(package_cli.package_name("win32", "AMD64"), "trail-windows-x86_64")
        self.assertEqual(package_cli.package_name("linux", "aarch64"), "trail-linux-arm64")
        with self.assertRaises(ValueError):
            package_cli.package_name("darwin", "arm64")

    def test_both_archives_hold_one_folder_with_everything(self):
        common = set(package_cli.LICENSES.values()) | {
            "runners/android/Artifacts/trail-runner-android.manifest.json",
            "runners/android/Artifacts/trail-runner-android.apk",
        }
        for windows in (True, False):
            with self.subTest(windows=windows):
                files = common | ({"trail.exe", "traild.exe", "trail-launcher.exe"} if windows else {"trail", "traild"})
                folder = self.assembled(f"trail-{windows}", windows)
                path = package_cli.archive(folder, self.root / "out", windows)
                if windows:
                    with zipfile.ZipFile(path) as package:
                        names = set(package.namelist())
                else:
                    with tarfile.open(path) as package:
                        names = {entry.name for entry in package if entry.isfile()}
                        self.assertEqual({entry.uname for entry in package}, {""})
                self.assertEqual(names, {f"{folder.name}/{file}" for file in files})
                digest = hashlib.sha256(path.read_bytes()).hexdigest()
                self.assertEqual(path.with_name(path.name + ".sha256").read_bytes(),
                                 f"{digest}  {path.name}\n".encode())

    def test_a_package_without_the_android_runner_is_refused(self):
        (self.runner / "trail-runner-android.manifest.json").unlink()
        with self.assertRaisesRegex(ValueError, "no packaged Android Runner"):
            self.assembled("trail")

    def test_a_stale_manifest_cannot_replace_the_apk(self):
        (self.runner / "trail-runner-android.apk").unlink()
        with self.assertRaisesRegex(ValueError, "no packaged Android Runner"):
            self.assembled("trail")

    def test_only_the_windows_package_requires_a_launcher(self):
        (self.binaries / "trail-launcher.exe").unlink()
        with self.assertRaises(FileNotFoundError):
            self.assembled("windows", windows=True)
        self.assertTrue((self.assembled("linux") / "trail").exists())

    def test_smoke_requires_the_release_and_protocol_to_match_exactly(self):
        daemon = {"productVersion": "1.2.3", "protocolVersion": {"major": 0, "minor": 7}}
        command = "trail 1.2.3 (protocol 0.7, build unknown)"
        package_cli.check_versions("1.2.3", command, daemon)
        for said, running in (
            (command.replace("1.2.3", "11.2.3"), daemon),
            (command, daemon | {"productVersion": "1.2.4"}),
            (command.replace("0.7", "0.6"), daemon),
        ):
            with self.subTest(said=said, running=running), self.assertRaisesRegex(ValueError, "same protocol"):
                package_cli.check_versions("1.2.3", said, running)

    def details(self, **changes):
        names = {"trail.exe": "Trail command line", "traild.exe": "Trail daemon", "trail-launcher.exe": "Trail launcher"}
        return {program: {"ProductName": "Trail", "ProductVersion": "1.2.3", "FileVersion": "1.2.3",
                          "OriginalFilename": program, "FileDescription": description} | changes.get(program, {})
                for program, description in names.items()}

    def test_the_windows_programs_must_name_the_product_and_carry_its_version(self):
        package_cli.check_details("1.2.3", self.details())
        wrong = (
            ("trail.exe", {"ProductVersion": "1.2.2"}, "ProductVersion"),
            ("traild.exe", {"FileVersion": "1.2"}, "FileVersion"),
            ("trail-launcher.exe", {"ProductName": "Other"}, "ProductName"),
            ("trail.exe", {"OriginalFilename": "trail-launcher.exe"}, "OriginalFilename"),
            ("trail.exe", {"FileDescription": ""}, "FileDescription"),
            ("trail-launcher.exe", {"FileDescription": "Trail command line"}, "describe themselves"),
        )
        for program, change, message in wrong:
            with self.subTest(program=program, change=change), self.assertRaisesRegex(ValueError, message):
                package_cli.check_details("1.2.3", self.details(**{program: change}))

    def test_a_program_without_details_is_refused(self):
        for program in package_cli.WINDOWS_PROGRAMS:
            details = self.details()
            details[program] = {}
            with self.subTest(program=program), self.assertRaisesRegex(ValueError, f"{program}: ProductName is None"):
                package_cli.check_details("1.2.3", details)

    @unittest.skipUnless(sys.platform == "win32", "file details are a Windows feature")
    def test_the_details_a_windows_program_carries_are_read(self):
        python = package_cli.file_details(Path(sys.executable))
        self.assertTrue(python["ProductName"] and python["ProductVersion"] and python["FileDescription"])
        with tempfile.TemporaryDirectory() as folder:
            plain = Path(folder) / "plain.exe"
            plain.write_bytes(b"MZ")
            self.assertEqual(package_cli.file_details(plain), {})

    def test_the_packaged_mcp_catalog_can_inspect_and_change_the_command(self):
        tools = [{"name": name} for name in ("get_command_link", "set_command_link", "list_toolsets")]
        report = {"tools": tools, "toolCount": 3, "visibleBytes": 400, "wireBytes": 600}
        self.assertEqual(package_cli.check_catalog(report), "MCP catalog (3 tools, 400 visible bytes, 600 wire bytes)")
        for missing in tools[:2]:
            with self.subTest(missing=missing), self.assertRaisesRegex(ValueError, missing["name"]):
                package_cli.check_catalog(report | {"tools": [tool for tool in tools if tool != missing], "toolCount": 2})
        with self.assertRaisesRegex(ValueError, "tool count"):
            package_cli.check_catalog(report | {"tools": tools + [tools[0]], "toolCount": 4})


if __name__ == "__main__":
    unittest.main()
