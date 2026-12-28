#!/usr/bin/env python3
"""Packages the command line for Windows (.zip) or Linux (.tar.gz): package-cli.py [--output DIR] [--skip-build]

Run it on the system the package is for. The archive holds one folder:

    trail, traild                 side by side: the command starts the daemon next to it
    trail-launcher.exe            stable entry point for the installed Windows command
    runners/android/Artifacts     the Runner APK Gradle packaged (./gradlew :app:packageRunnerArtifact)
    LICENSE, NOTICE, licenses     Trail's license and those of what is inside

The name is stable across tags. Packaging writes <archive>.sha256, unpacks the archive elsewhere
and checks the MCP catalog. The command and its daemon must agree on product and protocol versions.
"""

import argparse
import hashlib
import json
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
RUNNER_FILES = ("trail-runner-android.apk", "trail-runner-android.manifest.json")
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
    command = ["cargo", "build", "--locked", "--release", "-p", "trail-cli", "-p", "trail-daemon"]
    if WINDOWS:
        command.extend(["--features", "trail-cli/native-launcher"])
    subprocess.run(command, cwd=ROOT / "rust", env=environment, check=True)


def assemble(folder, binaries, windows=WINDOWS):
    folder.mkdir(parents=True)
    commands = ("trail.exe", "traild.exe", "trail-launcher.exe") if windows else ("trail", "traild")
    for command in commands:
        target = folder / command
        shutil.copyfile(binaries / target.name, target)
        target.chmod(0o755)
    if not all((RUNNER / name).is_file() for name in RUNNER_FILES):
        raise ValueError(f"no packaged Android Runner at {RUNNER}: run ./gradlew :app:packageRunnerArtifact in android")
    artifacts = folder / "runners/android/Artifacts"
    artifacts.mkdir(parents=True)
    for name in RUNNER_FILES:
        shutil.copyfile(RUNNER / name, artifacts / name)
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


def check_versions(version, command, daemon):
    protocol = daemon["protocolVersion"]
    prefix = f'trail {version} (protocol {protocol["major"]}.{protocol["minor"]}, build '
    if daemon.get("productVersion") != version or not command.startswith(prefix) or not command.endswith(")"):
        raise ValueError(f"the command and daemon must both be Trail {version} and speak the same protocol")


def check_catalog(report):
    names = {tool["name"] for tool in report["tools"]}
    missing = {"get_command_link", "set_command_link"} - names
    if missing:
        raise ValueError("the packaged MCP catalog is missing " + ", ".join(sorted(missing)))
    if len(names) != report["toolCount"] or len(names) != len(report["tools"]):
        raise ValueError("the MCP tool count must match the number of unique tool names")
    return f'MCP catalog ({len(names)} tools, {report["visibleBytes"]} visible bytes, {report["wireBytes"]} wire bytes)'


def smoke(path, version):
    """The archive works away from this tree, with a data folder of its own."""
    with tempfile.TemporaryDirectory(prefix="trail-package-", ignore_cleanup_errors=True) as temporary:
        shutil.unpack_archive(path, temporary)
        folder, = Path(temporary).iterdir()
        environment = {name: value for name, value in os.environ.items() if not name.startswith("TRAIL_")}
        environment["TRAIL_HOME"] = str(Path(temporary) / "home")
        environment["TRAIL_COMMAND_LINK_DIR"] = str(Path(temporary) / "bin")

        def trail(*arguments):
            result = subprocess.run([folder / ("trail" + SUFFIX), *arguments], env=environment, cwd=temporary,
                                    stdout=subprocess.PIPE, encoding="utf-8", timeout=120, check=True)
            return result.stdout

        said = trail("--version").strip()
        print(check_catalog(json.loads(trail("mcp", "catalog", "--toolset", "all", "--json"))["data"]))
        try:
            trail("daemon", "start")
            status = json.loads(trail("daemon", "status", "--json"))["data"]
            if status["state"] != "running":
                raise ValueError("the packaged daemon did not start")
            check_versions(version, said, status["daemon"])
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
