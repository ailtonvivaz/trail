#!/usr/bin/env python3
"""Archive Trail Remote for TestFlight and, when signed, export and check the .ipa.

Nothing here talks to App Store Connect: the .ipa stays on the machine that built it.

  remote_testflight.py rehearse [--signed] [--work DIR] [--jobs N]   build (and, signed, export and check)
  remote_testflight.py cleanup --work DIR                  remove the keychain and profile it added
  remote_testflight.py check-ref                           signing runs only from the default branch
  remote_testflight.py xcodegen --dest DIR                 download the pinned XcodeGen

The version comes from /VERSION. The build number is the number of commits in HEAD: it needs no
Apple access, is the same on a Mac and on a runner, and grows with every merge into the default
branch.

A signed run reads the App Store provisioning profile from TESTFLIGHT_PROVISIONING_PROFILE (base64)
and takes the team from it. In GitHub Actions it also reads TESTFLIGHT_CERTIFICATE (an Apple
Distribution .p12, base64) and TESTFLIGHT_CERTIFICATE_PASSWORD; on a Mac without them the
distribution identity already in the keychain signs. No certificate or profile is created,
downloaded or deleted at Apple.
"""

import argparse
import base64
import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parent.parent
BUNDLE_ID = "app.vivaz.Trail"
SCHEME = "TrailRemote"
PROJECT = ROOT / "Apps/TrailRemote/TrailRemote.xcodeproj"
ENTITLEMENTS = ROOT / "Apps/TrailRemote/Entitlements/TrailRemote.entitlements"
IDENTITY = "Apple Distribution"
PROFILE_SECRET = "TESTFLIGHT_PROVISIONING_PROFILE"
CERTIFICATE_SECRETS = ("TESTFLIGHT_CERTIFICATE", "TESTFLIGHT_CERTIFICATE_PASSWORD")
SECRET_PREFIX = "TESTFLIGHT_"
XCODEGEN_URL = "https://github.com/yonaskolb/XcodeGen/releases/download/2.45.4/xcodegen.zip"
XCODEGEN_SHA256 = "090ec29491aad50aec10631bf6e62253fed733c50f3aab0f5ffc86bc170bdbef"


class Failure(Exception):
    """A message that is safe to print in a public log."""


def missing_secrets(environment, in_actions):
    required = (PROFILE_SECRET, *(CERTIFICATE_SECRETS if in_actions else ()))
    return [name for name in required if not environment.get(name, "").strip()]


def check_ref(ref, default_branch):
    if not default_branch or ref != f"refs/heads/{default_branch}":
        raise Failure(f"Signing runs only from the default branch ({default_branch or 'unknown'}), not {ref or 'unknown'}.")


def check_profile(profile, now):
    """Returns (team, name, uuid) of an App Store profile for Trail Remote."""
    entitlements = profile.get("Entitlements", {})
    teams = profile.get("TeamIdentifier") or [""]
    team, name, uuid = teams[0], profile.get("Name", ""), profile.get("UUID", "")
    if not re.fullmatch(r"[A-Z0-9]{10}", team) or not name or not re.fullmatch(r"[0-9a-fA-F-]{36}", uuid):
        raise Failure("The provisioning profile has no usable team, name or UUID.")
    problems = []
    if entitlements.get("application-identifier") != f"{team}.{BUNDLE_ID}":
        problems.append(f"it is not for the App ID {BUNDLE_ID}")
    if "ProvisionedDevices" in profile or profile.get("ProvisionsAllDevices") or entitlements.get("get-task-allow"):
        problems.append("it is not an App Store profile")
    if "com.apple.developer.associated-domains" not in entitlements:
        problems.append("it lacks Associated Domains")
    expires = profile.get("ExpirationDate")
    if expires is None or expires <= now:
        problems.append("it has expired")
    if problems:
        raise Failure("The provisioning profile cannot be used: " + "; ".join(problems) + ".")
    return team, name, uuid


def check_info(info, version, build):
    expected = {"CFBundleIdentifier": BUNDLE_ID, "CFBundleShortVersionString": version, "CFBundleVersion": build}
    wrong = [f"{key} is {info.get(key)!r}, expected {value!r}" for key, value in expected.items()
             if info.get(key) != value]
    if wrong:
        raise Failure("Wrong Info.plist: " + "; ".join(wrong) + ".")


def check_entitlements(signed, wanted, team):
    """`wanted` is the app's entitlements file. Values are not printed: they carry the team."""
    expected = {**wanted, "application-identifier": f"{team}.{BUNDLE_ID}",
                "com.apple.developer.team-identifier": team, "beta-reports-active": True}
    wrong = sorted(key for key, value in expected.items() if signed.get(key) != value)
    if signed.get("get-task-allow"):
        wrong.append("get-task-allow")
    if wrong:
        raise Failure("Wrong entitlements in the signed app: " + ", ".join(wrong) + ".")


def redact(text, values):
    for value in sorted(filter(None, values), key=len, reverse=True):
        text = text.replace(value, "***")
    text = re.sub(r"(Apple|iPhone) (Distribution|Development):[^\"'\n]*", r"\1 \2: ***", text)
    text = re.sub(r"[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}|\b[0-9A-F]{40}\b", "***", text)
    # A team id: ten capitals and digits, with at least one of each.
    return re.sub(r"\b(?=[A-Z0-9]*[0-9])(?=[A-Z0-9]*[A-Z])[A-Z0-9]{10}\b", "***", text)


class Rehearsal:
    def __init__(self, work, environment, jobs=None):
        self.work = work
        self.jobs = jobs
        self.in_actions = environment.get("GITHUB_ACTIONS") == "true"
        self.environment = dict(environment)
        # Build tools and package plugins run without the secrets.
        self.child_environment = {k: v for k, v in environment.items() if not k.startswith(SECRET_PREFIX)}
        self.private = []
        self.state_path = work / "state.json"

    def mask(self, *values):
        self.private.extend(values)
        if self.in_actions:
            for value in filter(None, values):
                print(f"::add-mask::{value}", flush=True)

    def run(self, what, command, capture=True):
        """Runs a command. A failure names the step, never the arguments."""
        result = subprocess.run([str(part) for part in command], cwd=ROOT, env=self.child_environment,
                                stdout=subprocess.PIPE if capture else None,
                                stderr=subprocess.PIPE if capture else None)
        if result.returncode != 0:
            detail = redact((result.stderr or b"").decode(errors="replace"), self.private).strip()
            raise Failure(f"{what} failed with status {result.returncode}." + (f"\n{detail}" if detail else ""))
        return result

    def xcodebuild(self, what, arguments, private_log):
        command = ["xcodebuild", *arguments, *(["-jobs", str(self.jobs)] if self.jobs else [])]
        if not private_log:
            self.run(what, [*command, "-quiet"], capture=False)
            return
        # Signing output names the team, the certificate's owner and the profile: it stays in a file.
        log = self.work / f"{what.lower().replace(' ', '-')}.log"
        with log.open("wb") as output:
            status = subprocess.run([str(part) for part in command], cwd=ROOT, env=self.child_environment,
                                    stdout=output, stderr=subprocess.STDOUT).returncode
        if status != 0:
            lines = log.read_text(errors="replace").splitlines()
            errors = [line for line in lines if "error:" in line.lower()]
            print(redact("\n".join((errors or lines)[-40:]), self.private), file=sys.stderr)
            where = "" if self.in_actions else f" Full log: {log}"
            raise Failure(f"{what} failed with status {status}.{where}")

    def remember(self, **entries):
        state = json.loads(self.state_path.read_text()) if self.state_path.exists() else {}
        state.update(entries)
        self.state_path.write_text(json.dumps(state))

    def import_certificate(self):
        certificate, password = (self.environment.get(name, "").strip() for name in CERTIFICATE_SECRETS)
        if not certificate:
            return
        keychain = self.work / "signing.keychain-db"
        p12 = self.work / "certificate.p12"
        keychain_password = secrets.token_hex(24)

        def keychains(*arguments):
            out = self.run("Reading the keychain list", ["security", *arguments]).stdout.decode()
            return [line.strip().strip('"') for line in out.splitlines() if line.strip()]

        self.remember(keychain=str(keychain), search_list=keychains("list-keychains", "-d", "user"),
                      default_keychain=keychains("default-keychain", "-d", "user"))
        try:
            p12.touch(mode=0o600)
            p12.write_bytes(base64.b64decode(certificate))
            self.run("Creating the keychain", ["security", "create-keychain", "-p", keychain_password, keychain])
            self.run("Setting the keychain timeout", ["security", "set-keychain-settings", "-lut", "21600", keychain])
            self.run("Unlocking the keychain", ["security", "unlock-keychain", "-p", keychain_password, keychain])
            self.run("Importing the certificate", ["security", "import", p12, "-k", keychain, "-P", password,
                                                   "-T", "/usr/bin/codesign", "-T", "/usr/bin/security"])
            self.run("Allowing codesign to use the key",
                     ["security", "set-key-partition-list", "-S", "apple-tool:,apple:,codesign:", "-s",
                      "-k", keychain_password, keychain])
        finally:
            p12.unlink(missing_ok=True)
        previous = json.loads(self.state_path.read_text())["search_list"]
        self.run("Searching the keychain", ["security", "list-keychains", "-d", "user", "-s", keychain, *previous])
        # xcodebuild looks for the identity in the default keychain.
        self.run("Selecting the keychain", ["security", "default-keychain", "-d", "user", "-s", keychain])
        identities = self.run("Listing identities",
                              ["security", "find-identity", "-v", "-p", "codesigning", keychain]).stdout.decode()
        names = re.findall(r'"([^"]+)"', identities)
        self.mask(*names)
        if not any(name.startswith(IDENTITY) for name in names):
            raise Failure(f"The certificate provides no valid {IDENTITY} identity.")

    def install_profile(self):
        raw = base64.b64decode(self.environment[PROFILE_SECRET])
        source = self.work / "profile.mobileprovision"
        self.remember()  # cleanup removes the copies in the work folder
        source.write_bytes(raw)
        decoded = self.run("Reading the provisioning profile", ["security", "cms", "-D", "-i", source]).stdout
        now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
        team, name, uuid = check_profile(plistlib.loads(decoded), now)
        self.mask(team, name, uuid)
        folder = Path.home() / "Library/Developer/Xcode/UserData/Provisioning Profiles"
        installed = folder / f"{uuid}.mobileprovision"
        if not installed.exists():
            folder.mkdir(parents=True, exist_ok=True)
            self.remember(profile=str(installed))
            installed.write_bytes(raw)
        return team, name

    def cleanup(self):
        """Undoes what the state file records. Returns False, keeping the file, if a setting stayed changed."""
        if not self.state_path.exists():
            return True
        state = json.loads(self.state_path.read_text())
        quiet = {"stdout": subprocess.DEVNULL, "stderr": subprocess.DEVNULL}
        restored = True
        if "keychain" in state:
            for command, previous in (("default-keychain", state.get("default_keychain")),
                                      ("list-keychains", state.get("search_list"))):
                if previous and subprocess.run(["security", command, "-d", "user", "-s", *previous],
                                               **quiet).returncode != 0:
                    print(f"Could not restore the {command} setting; run cleanup again.", file=sys.stderr)
                    restored = False
            # Absent when the run stopped before creating it.
            subprocess.run(["security", "delete-keychain", state["keychain"]], **quiet)
        for path in (state.get("profile"), self.work / "certificate.p12", self.work / "profile.mobileprovision"):
            if path:
                Path(path).unlink(missing_ok=True)
        if restored:
            self.state_path.unlink()
        return restored

    def version_and_build(self):
        version = (ROOT / "VERSION").read_text().strip()
        if not re.fullmatch(r"(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)", version):
            raise Failure("VERSION must hold major.minor.patch.")
        if self.run("Reading git", ["git", "rev-parse", "--is-shallow-repository"]).stdout.strip() != b"false":
            raise Failure("The build number counts the commits: check out the full history (fetch-depth: 0).")
        build = self.run("Counting commits", ["git", "rev-list", "--count", "HEAD"]).stdout.decode().strip()
        return version, build

    def generate_project(self):
        self.run("Generating the project", ["bash", "Apps/TrailRemote/Scripts/generate-project.sh"], capture=False)
        # The project resolves the packages at the revisions this repository pins.
        resolved = PROJECT / "project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        resolved.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / "Package.resolved", resolved)

    def archive(self, version, build, signing):
        archive = self.work / "TrailRemote.xcarchive"
        shutil.rmtree(archive, ignore_errors=True)
        if signing:
            team, profile = signing
            settings = [
                "CODE_SIGN_STYLE=Manual", f"DEVELOPMENT_TEAM={team}", f"CODE_SIGN_IDENTITY={IDENTITY}",
                # Only the app takes the profile; package targets accept none.
                "PROVISIONING_PROFILE_SPECIFIER=$(TRAIL_PROFILE_$(TARGET_NAME))", f"TRAIL_PROFILE_{SCHEME}={profile}",
            ]
        else:
            settings = ["CODE_SIGNING_ALLOWED=NO"]
        self.xcodebuild("Archive", [
            "archive", "-project", PROJECT, "-scheme", SCHEME, "-configuration", "Release",
            "-destination", "generic/platform=iOS", "-archivePath", archive,
            "-derivedDataPath", self.work / "DerivedData",
            "-skipPackagePluginValidation", "-skipMacroValidation", "-onlyUsePackageVersionsFromResolvedFile",
            f"TRAIL_BUNDLE_ID_PREFIX={BUNDLE_ID.rsplit('.', 1)[0]}",
            f"MARKETING_VERSION={version}", f"CURRENT_PROJECT_VERSION={build}", *settings,
        ], private_log=bool(signing))
        apps = list((archive / "Products/Applications").glob("*.app"))
        if len(apps) != 1:
            raise Failure("The archive must hold exactly one app.")
        check_info(plistlib.loads((apps[0] / "Info.plist").read_bytes()), version, build)
        return archive

    def export(self, archive, team, profile):
        options = self.work / "ExportOptions.plist"
        options.write_bytes(plistlib.dumps({
            "method": "app-store-connect", "destination": "export", "signingStyle": "manual",
            "teamID": team, "signingCertificate": IDENTITY, "provisioningProfiles": {BUNDLE_ID: profile},
            "manageAppVersionAndBuildNumber": False,
        }))
        folder = self.work / "export"
        shutil.rmtree(folder, ignore_errors=True)
        self.xcodebuild("Export", ["-exportArchive", "-archivePath", archive, "-exportPath", folder,
                                   "-exportOptionsPlist", options], private_log=True)
        ipas = list(folder.glob("*.ipa"))
        if len(ipas) != 1:
            raise Failure("The export must produce exactly one .ipa.")
        return ipas[0]

    def verify(self, ipa, version, build, team):
        folder = self.work / "ipa"
        shutil.rmtree(folder, ignore_errors=True)
        self.run("Unpacking the .ipa", ["ditto", "-x", "-k", ipa, folder])
        apps = list((folder / "Payload").glob("*.app"))
        if len(apps) != 1:
            raise Failure("The .ipa must hold exactly one app.")
        app = apps[0]
        check_info(plistlib.loads((app / "Info.plist").read_bytes()), version, build)
        self.run("Verifying the signature", ["codesign", "--verify", "--deep", "--strict", app])
        described = self.run("Reading the signature", ["codesign", "-dvv", app]).stderr.decode()
        authority = re.search(r"^Authority=(.*)$", described, re.MULTILINE)
        if not authority or not authority.group(1).startswith(IDENTITY + ":"):
            raise Failure(f"The app is not signed with an {IDENTITY} certificate.")
        signed = self.run("Reading the entitlements", ["codesign", "-d", "--entitlements", "-", "--xml", app]).stdout
        check_entitlements(plistlib.loads(signed), plistlib.loads(ENTITLEMENTS.read_bytes()), team)
        embedded = self.run("Reading the embedded profile",
                            ["security", "cms", "-D", "-i", app / "embedded.mobileprovision"]).stdout
        now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
        check_profile(plistlib.loads(embedded), now)

    def rehearse(self, signed):
        if signed:
            missing = missing_secrets(self.environment, self.in_actions)
            if missing:
                raise Failure("Missing secrets: " + ", ".join(missing) + ".")
        version, build = self.version_and_build()
        print(f"Trail Remote {version} ({build}), {'signed' if signed else 'unsigned'}", flush=True)
        self.generate_project()
        if not signed:
            self.archive(version, build, None)
            print("Unsigned Release archive: bundle id, version and build are as expected.")
            return
        if not self.cleanup():
            raise Failure("An earlier run in this work folder could not be cleaned up.")
        try:
            self.import_certificate()
            team, profile = self.install_profile()
            archive = self.archive(version, build, (team, profile))
            ipa = self.export(archive, team, profile)
            self.verify(ipa, version, build, team)
            print("Signed .ipa: bundle id, version, build, distribution signature and entitlements are as expected.")
            if not self.in_actions:
                print(f".ipa: {ipa}")
        finally:
            self.cleanup()


def install_xcodegen(destination):
    destination.mkdir(parents=True, exist_ok=True)
    package = destination / "xcodegen.zip"
    with urllib.request.urlopen(XCODEGEN_URL, timeout=120) as response:
        data = response.read()
    if hashlib.sha256(data).hexdigest() != XCODEGEN_SHA256:
        raise Failure("The XcodeGen download does not match its pinned SHA-256.")
    package.write_bytes(data)
    with zipfile.ZipFile(package) as archive:
        archive.extractall(destination)
    binary = destination / "xcodegen/bin/xcodegen"
    binary.chmod(0o755)
    return binary.parent


def main(arguments):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    rehearse = commands.add_parser("rehearse")
    rehearse.add_argument("--signed", action="store_true")
    rehearse.add_argument("--work", type=Path)
    rehearse.add_argument("--jobs", type=int, help="limit parallel build tasks")
    cleanup = commands.add_parser("cleanup")
    cleanup.add_argument("--work", type=Path, required=True)
    commands.add_parser("check-ref")
    xcodegen = commands.add_parser("xcodegen")
    xcodegen.add_argument("--dest", type=Path, required=True)
    options = parser.parse_args(arguments)

    if options.command == "check-ref":
        check_ref(os.environ.get("GITHUB_REF", ""), os.environ.get("DEFAULT_BRANCH", ""))
    elif options.command == "xcodegen":
        folder = install_xcodegen(options.dest.resolve())
        if "GITHUB_PATH" in os.environ:
            with open(os.environ["GITHUB_PATH"], "a") as path_file:
                path_file.write(f"{folder}\n")
        else:
            print(folder)
    else:
        work = (options.work or Path(tempfile.mkdtemp(prefix="trail-remote-"))).resolve()
        work.mkdir(parents=True, exist_ok=True)
        rehearsal = Rehearsal(work, os.environ, getattr(options, "jobs", None))
        if options.command == "cleanup":
            if not rehearsal.cleanup():
                raise Failure("Cleanup is incomplete.")
        else:
            print(f"Work folder: {work}", flush=True)
            rehearsal.rehearse(options.signed)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except Failure as failure:
        sys.exit(str(failure))
