#!/usr/bin/env python3
"""Build Trail Mobile for TestFlight and, when asked, send it to the testers.

  mobile_testflight.py run [--mode unsigned|signed|upload] [--work DIR] [--jobs N]
  mobile_testflight.py cleanup --work DIR              remove the keychain and profile a run added
  mobile_testflight.py check-ref                       signing runs only from the default branch
  mobile_testflight.py tool xcodegen|asc --dest DIR    download a pinned tool

  unsigned  Release archive without signing.
  signed    archive signed for the App Store, .ipa exported and checked. Nothing is sent.
  upload    as signed, then the .ipa goes to App Store Connect: processing, What to Test, the
            external group and Beta App Review (mobile_testflight_store.py).

The version comes from /VERSION. The build number is the number of commits in HEAD: it needs no
Apple access, is the same on a Mac and on a runner, and grows with every merge into the default
branch.

signed and upload read the App Store provisioning profile from TESTFLIGHT_PROVISIONING_PROFILE
(base64) and take the team from it. In GitHub Actions they also read TESTFLIGHT_CERTIFICATE (an
Apple Distribution .p12, base64) and TESTFLIGHT_CERTIFICATE_PASSWORD; on a Mac without them the
distribution identity already in the keychain signs. upload also needs an App Store Connect API
key with the App Manager role (TESTFLIGHT_API_KEY, the .p8 in base64, TESTFLIGHT_API_KEY_ID and
TESTFLIGHT_API_ISSUER) and the tester notes in WHAT_TO_TEST. ACCEPT_ANOTHER_IN_REVIEW=true sends
even while another build waits for review. Testers are never notified automatically. No certificate or profile is created,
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
import unicodedata
import urllib.request
import zipfile

from mobile_testflight_store import AppStore, Failure, release_leftovers

ROOT = Path(__file__).resolve().parent.parent
BUNDLE_ID = "app.vivaz.Trail"
SCHEME = "TrailMobile"
PROJECT = ROOT / "Apps/TrailMobile/TrailMobile.xcodeproj"
ENTITLEMENTS = ROOT / "Apps/TrailMobile/Entitlements/TrailMobile.entitlements"
IDENTITY = "Apple Distribution"
PROTOCOL_SOURCE = "Sources/Core/TrailRuntime/ProtocolVersion.swift"
PROFILE_SECRET = "TESTFLIGHT_PROVISIONING_PROFILE"
CERTIFICATE_SECRETS = ("TESTFLIGHT_CERTIFICATE", "TESTFLIGHT_CERTIFICATE_PASSWORD")
API_SECRETS = ("TESTFLIGHT_API_KEY", "TESTFLIGHT_API_KEY_ID", "TESTFLIGHT_API_ISSUER")
SECRET_PREFIX = "TESTFLIGHT_"
MODES = ("unsigned", "signed", "upload")
# Pinned tools: (download, SHA-256).
TOOLS = {
    "xcodegen": ("https://github.com/yonaskolb/XcodeGen/releases/download/2.45.4/xcodegen.zip",
                 "090ec29491aad50aec10631bf6e62253fed733c50f3aab0f5ffc86bc170bdbef"),
    "asc": ("https://github.com/rorkai/App-Store-Connect-CLI/releases/download/7.17.0/asc_7.17.0_macOS_arm64",
            "d4b1339903739da1c4142de8306e9c70b078b94e406124ae454eb5cdae5ffcf3"),
}


def missing_secrets(environment, in_actions, upload=False):
    required = (PROFILE_SECRET, *(CERTIFICATE_SECRETS if in_actions else ()),
                *((*API_SECRETS, "WHAT_TO_TEST") if upload else ()))
    return [name for name in required if not environment.get(name, "").strip()]


def check_ref(ref, default_branch):
    if not default_branch or ref != f"refs/heads/{default_branch}":
        raise Failure(f"Signing runs only from the default branch ({default_branch or 'unknown'}), not {ref or 'unknown'}.")


def protocol_version(source):
    found = re.search(r"static let current = ProtocolVersion\(major: (\d+), minor: (\d+)\)", source)
    if not found:
        raise Failure(f"Cannot read the protocol version from {PROTOCOL_SOURCE}.")
    return f"{found.group(1)}.{found.group(2)}"


def check_protocol(mobile_source, released_source, release):
    """Trail Mobile connects only to a Mac of its own protocol: testers have the released Mac app."""
    mobile, released = protocol_version(mobile_source), protocol_version(released_source)
    if mobile != released:
        raise Failure(f"This Trail Mobile speaks protocol {mobile} and the Mac app released as {release} speaks "
                      f"{released}: testers could not connect. Nothing was sent: release the Mac app first.")


def check_profile(profile, now):
    """Returns (team, name, uuid) of an App Store profile for Trail Mobile."""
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
    text = re.sub(r"\b[0-9]{9,12}\b", "***", text)
    # A team id: ten capitals and digits, with at least one of each.
    return re.sub(r"\b(?=[A-Z0-9]*[0-9])(?=[A-Z0-9]*[A-Z])[A-Z0-9]{10}\b", "***", text)


class Run:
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

    def app_store(self, read_only):
        key, key_id, issuer = (self.environment[name].strip() for name in API_SECRETS)
        environment = {**self.child_environment, "ASC_PRIVATE_KEY_B64": key, "ASC_KEY_ID": key_id,
                       "ASC_ISSUER_ID": issuer, "ASC_BYPASS_KEYCHAIN": "1", "ASC_TELEMETRY_DISABLED": "1",
                       "ASC_CONFIG_PATH": str(self.work / "asc-config.json")}
        self.private.extend((key, key_id, issuer))
        if read_only:
            environment["ASC_READ_ONLY"] = "1"

        # Fetched and checked at each use, run by its path: the build in between runs package plugins,
        # which could replace a binary downloaded earlier.
        tools = Path(tempfile.mkdtemp(prefix="asc-", dir=self.work))
        asc = install_tool("asc", tools) / "asc"

        def call(arguments):
            what = "asc " + " ".join(part for part in arguments[:3] if not str(part).startswith("-"))
            result = subprocess.run([str(asc), *(str(part) for part in arguments), "--output", "json"],
                                    cwd=self.work, env=environment, capture_output=True)
            if result.returncode != 0:
                detail = redact(result.stderr.decode(errors="replace"), self.private).strip()[-2000:]
                raise Failure(f"{redact(what, self.private)} failed with status {result.returncode}.\n{detail}")
            try:
                return json.loads(result.stdout or b"null")
            except ValueError:
                raise Failure(f"{redact(what, self.private)} did not answer with JSON.") from None

        return AppStore(call, self.mask, BUNDLE_ID,
                        accept_another_in_review=self.environment.get("ACCEPT_ANOTHER_IN_REVIEW") == "true")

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

    def check_released_mac(self):
        """The latest release is the highest v* tag: publishing a release is what creates one."""
        tags = self.run("Listing the releases",
                        ["git", "tag", "--list", "v*", "--sort=-v:refname"]).stdout.decode().split()
        if not tags:
            raise Failure("No v* release tag here: check out the tags (fetch-depth: 0).")
        released = self.run("Reading the released protocol",
                            ["git", "show", f"{tags[0]}:{PROTOCOL_SOURCE}"]).stdout.decode()
        check_protocol((ROOT / PROTOCOL_SOURCE).read_text(), released, tags[0])

    def generate_project(self):
        self.run("Generating the project", ["bash", "Apps/TrailMobile/Scripts/generate-project.sh"], capture=False)
        # The project resolves the packages at the revisions this repository pins.
        resolved = PROJECT / "project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        resolved.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / "Package.resolved", resolved)

    def archive(self, version, build, signing):
        archive = self.work / "TrailMobile.xcarchive"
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
        return release_leftovers(app)

    def run_mode(self, mode):
        signed, upload = mode != "unsigned", mode == "upload"
        if signed:
            if self.in_actions:
                check_ref(self.environment.get("GITHUB_REF", ""), self.environment.get("DEFAULT_BRANCH", ""))
            missing = missing_secrets(self.environment, self.in_actions, upload)
            if missing:
                raise Failure("Missing secrets or notes: " + ", ".join(missing) + ".")
            # App Store Connect refuses emoji in What to Test, and only after the build was processed.
            if upload and any(unicodedata.category(c) == "So" or ord(c) > 0xFFFF
                              for c in self.environment["WHAT_TO_TEST"]):
                raise Failure("What to Test cannot hold emoji or pictographs.")
        version, build = self.version_and_build()
        print(f"Trail Mobile {version} ({build}), {mode}", flush=True)
        if upload:
            # Before the long build: what would refuse the upload anyway.
            self.check_released_mac()
            store = self.app_store(read_only=True)
            store.find()
            store.refuse_if_another_in_review(version, build)
        self.generate_project()
        if not signed:
            archive = self.archive(version, build, None)
            report_leftovers(release_leftovers(next((archive / "Products/Applications").glob("*.app"))))
            print("Unsigned Release archive: bundle id, version and build are as expected.")
            return
        if not self.cleanup():
            raise Failure("An earlier run in this work folder could not be cleaned up.")
        try:
            self.import_certificate()
            team, profile = self.install_profile()
            archive = self.archive(version, build, (team, profile))
            ipa = self.export(archive, team, profile)
            leftovers = self.verify(ipa, version, build, team)
        finally:
            # The signing material is not needed to send the .ipa.
            self.cleanup()
        print("Signed .ipa: bundle id, version, build, distribution signature and entitlements are as expected.")
        report_leftovers(leftovers)
        if not upload:
            if not self.in_actions:
                print(f".ipa: {ipa}")
            return
        if leftovers:
            raise Failure("The app still carries sample or debug content. Nothing was sent.")
        store = self.app_store(read_only=False)
        store.find()
        store.send(ipa, version, build, self.environment["WHAT_TO_TEST"].strip())


def report_leftovers(leftovers):
    if leftovers:
        print("Sample or debug content in the app, which `upload` refuses:\n  " + "\n  ".join(leftovers[:20]))


def install_tool(name, destination):
    """Downloads a pinned tool and returns the folder that holds its binary."""
    url, sha256 = TOOLS[name]
    destination.mkdir(parents=True, exist_ok=True)
    with urllib.request.urlopen(url, timeout=120) as response:
        data = response.read()
    if hashlib.sha256(data).hexdigest() != sha256:
        raise Failure(f"The {name} download does not match its pinned SHA-256.")
    if url.endswith(".zip"):
        package = destination / f"{name}.zip"
        package.write_bytes(data)
        with zipfile.ZipFile(package) as archive:
            archive.extractall(destination)
        binary = destination / "xcodegen/bin/xcodegen"
    else:
        binary = destination / name
        binary.write_bytes(data)
    binary.chmod(0o755)
    return binary.parent


def main(arguments):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    run = commands.add_parser("run")
    run.add_argument("--mode", choices=MODES, default="unsigned")
    run.add_argument("--work", type=Path)
    run.add_argument("--jobs", type=int, help="limit parallel build tasks")
    cleanup = commands.add_parser("cleanup")
    cleanup.add_argument("--work", type=Path, required=True)
    commands.add_parser("check-ref")
    tool = commands.add_parser("tool")
    tool.add_argument("name", choices=sorted(TOOLS))
    tool.add_argument("--dest", type=Path, required=True)
    options = parser.parse_args(arguments)

    if options.command == "check-ref":
        check_ref(os.environ.get("GITHUB_REF", ""), os.environ.get("DEFAULT_BRANCH", ""))
    elif options.command == "tool":
        folder = install_tool(options.name, options.dest.resolve())
        if "GITHUB_PATH" in os.environ:
            with open(os.environ["GITHUB_PATH"], "a") as path_file:
                path_file.write(f"{folder}\n")
        else:
            print(folder)
    else:
        work = (options.work or Path(tempfile.mkdtemp(prefix="trail-mobile-"))).resolve()
        work.mkdir(parents=True, exist_ok=True)
        runner = Run(work, os.environ, getattr(options, "jobs", None))
        if options.command == "cleanup":
            if not runner.cleanup():
                raise Failure("Cleanup is incomplete.")
        else:
            print(f"Work folder: {work}", flush=True)
            runner.run_mode(options.mode)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except Failure as failure:
        sys.exit(str(failure))
