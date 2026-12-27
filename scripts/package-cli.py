#!/usr/bin/env python3
"""Packages the command line for Windows (.zip) or Linux (.tar.gz): package-cli.py [--output DIR] [--skip-build]

Run it on the system the package is for. The archive holds one folder:

    trail, traild                 side by side: the command starts the daemon next to it
    runners/android/Artifacts     the Runner APK Gradle packaged (./gradlew :app:packageRunnerArtifact)
    LICENSE, NOTICE, licenses     Trail's license and those of what is inside

The name has no version, so that releases/latest/download always finds the newest: the installers use it.
It then unpacks the archive elsewhere and starts the daemon from there, and writes <archive>.sha256.
"""

import argparse
import hashlib
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parent.parent
RUNNER = ROOT / "android/app/build/trail-artifacts"
WINDOWS = sys.platform == "win32"
SUFFIX = ".exe" if WINDOWS else ""
COMMANDS = ("trail", "traild")
LICENSES = {
    "LICENSE": "LICENSE",
    "NOTICE": "NOTICE",
    "THIRD_PARTY_LICENSES.txt": "THIRD_PARTY_LICENSES.txt",
    "rust/THIRD_PARTY_LICENSES.txt": "TRAIL-RUST-LICENSES.txt",
}


def package_name(system, machine):
    systems = {"win32": "windows", "linux": "linux"}
    machines = {"amd64": "x86_64", "x86_64": "x86_64", "arm64": "arm64", "aarch64": "arm64"}
    if system not in systems:
        raise ValueError("packages are made on Windows and Linux; the Mac app has its own")
    return f"trail-{systems[system]}-{machines[machine.lower()]}"


def build():
    environment = dict(os.environ)
    if WINDOWS:
        # A Windows without the Visual C++ runtime has no VCRUNTIME140.dll: it goes inside.
        flags = environment.get("RUSTFLAGS", "")
        environment["RUSTFLAGS"] = f"{flags} -C target-feature=+crt-static".strip()
    # build-rust.sh keeps line tables for the Mac's crash reports; nothing here reads them.
    environment["CARGO_PROFILE_RELEASE_STRIP"] = "symbols"
    subprocess.run(["cargo", "build", "--locked", "--release", "-p", "trail-cli", "-p", "trail-daemon"],
                   cwd=ROOT / "rust", env=environment, check=True)


def assemble(folder, binaries):
    folder.mkdir(parents=True)
    for command in COMMANDS:
        target = folder / (command + SUFFIX)
        shutil.copyfile(binaries / target.name, target)
        target.chmod(0o755)
    if not any(RUNNER.glob("*.manifest.json")):
        raise ValueError(f"no packaged Android Runner at {RUNNER}: run ./gradlew :app:packageRunnerArtifact in android")
    shutil.copytree(RUNNER, folder / "runners/android/Artifacts")
    for source, name in LICENSES.items():
        shutil.copyfile(ROOT / source, folder / name)


def archive(folder, output, windows=WINDOWS):
    output.mkdir(parents=True, exist_ok=True)
    path = output / (folder.name + (".zip" if windows else ".tar.gz"))
    if windows:
        with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as package:
            for file in sorted(folder.rglob("*")):
                if file.is_file():
                    package.write(file, file.relative_to(folder.parent).as_posix())
    else:
        def owned_by_nobody(entry):
            entry.uid = entry.gid = 0
            entry.uname = entry.gname = ""
            return entry
        with tarfile.open(path, "w:gz") as package:
            package.add(folder, folder.name, filter=owned_by_nobody)
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    path.with_name(path.name + ".sha256").write_text(f"{digest}  {path.name}\n", encoding="ascii", newline="\n")
    return path


def smoke(path, version):
    """The archive works away from this tree, with a data folder of its own."""
    with tempfile.TemporaryDirectory(prefix="trail-package-", ignore_cleanup_errors=True) as temporary:
        shutil.unpack_archive(path, temporary)
        folder, = Path(temporary).iterdir()
        environment = {name: value for name, value in os.environ.items() if not name.startswith("TRAIL_")}
        environment["TRAIL_HOME"] = str(Path(temporary) / "home")

        def trail(*arguments):
            result = subprocess.run([folder / ("trail" + SUFFIX), *arguments], env=environment, cwd=temporary,
                                    stdout=subprocess.PIPE, encoding="utf-8", timeout=120, check=True)
            return result.stdout

        said = trail("--version")
        if version not in said:
            raise ValueError(f"the package says {said.strip()!r}, not {version}")
        try:
            trail("daemon", "start")
            status = trail("daemon", "status")
            if "Trail daemon is running." not in status:
                raise ValueError(f"the packaged daemon did not start: {status}")
        finally:
            trail("daemon", "stop")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--output", type=Path, default=ROOT / "rust/target/package")
    parser.add_argument("--skip-build", action="store_true", help="package what rust/target/release already holds")
    arguments = parser.parse_args()
    version = (ROOT / "VERSION").read_text(encoding="utf-8").strip()
    name = package_name(sys.platform, platform.machine())
    if not arguments.skip_build:
        build()
    with tempfile.TemporaryDirectory(prefix="trail-package-") as temporary:
        folder = Path(temporary) / name
        assemble(folder, ROOT / "rust/target/release")
        path = archive(folder, arguments.output)
    smoke(path, version)
    print(path)


if __name__ == "__main__":
    main()
