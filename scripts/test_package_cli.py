import hashlib
import importlib.util
from pathlib import Path
import tarfile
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
        for command in package_cli.COMMANDS:
            (self.binaries / (command + package_cli.SUFFIX)).write_bytes(command.encode())
        (self.runner / "runner.manifest.json").write_text("{}")
        (self.runner / "runner.apk").write_bytes(b"apk")

    def assembled(self, name):
        folder = self.root / name
        with patch.object(package_cli, "RUNNER", self.runner):
            package_cli.assemble(folder, self.binaries)
        return folder

    def test_names_have_the_system_and_the_machine(self):
        self.assertEqual(package_cli.package_name("win32", "AMD64"), "trail-windows-x86_64")
        self.assertEqual(package_cli.package_name("linux", "aarch64"), "trail-linux-arm64")
        with self.assertRaises(ValueError):
            package_cli.package_name("darwin", "arm64")

    def test_both_archives_hold_one_folder_with_everything(self):
        files = {name + package_cli.SUFFIX for name in package_cli.COMMANDS} | set(package_cli.LICENSES.values())
        files |= {"runners/android/Artifacts/runner.manifest.json", "runners/android/Artifacts/runner.apk"}
        for windows in (True, False):
            with self.subTest(windows=windows):
                folder = self.assembled(f"trail-{windows}")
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
        (self.runner / "runner.manifest.json").unlink()
        with self.assertRaisesRegex(ValueError, "no packaged Android Runner"):
            self.assembled("trail")


if __name__ == "__main__":
    unittest.main()
