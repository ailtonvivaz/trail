"""The App Store Connect side of scripts/mobile_testflight.py: what may be sent, and sending it.

Every request goes through the `asc` CLI. Nothing here prints an app, group or build id: the log of
a public repository shows build numbers and states only.
"""

import json
import plistlib
import time

GROUP = "Alpha"
NOTES_LOCALE = "en-US"
# Sample and debug code a Release build of Trail Mobile must not carry: type names left in the
# binary, and String Catalog key prefixes.
SAMPLE_TYPES = ("MockDeviceScreen", "SampleScreenOverlay", "SampleWifiConnectionService", "LocalDeviceService")
SAMPLE_KEYS = ("debug.", "sample.")
IN_REVIEW = ("WAITING_FOR_BETA_REVIEW", "IN_BETA_REVIEW")
NEEDS_SUBMISSION = "READY_FOR_BETA_SUBMISSION"
TESTABLE = ("READY_FOR_BETA_TESTING", "READY_FOR_TESTING", "BETA_APPROVED", "IN_BETA_TESTING")


class Failure(Exception):
    """A message that is safe to print in a public log."""


def release_leftovers(app):
    """Names the sample and debug content found in a built app."""
    found = set()
    for path in sorted(app.rglob("*")):
        if not path.is_file():
            continue
        data = path.read_bytes()
        if path.suffix == ".strings":
            found.update(f"text key {key}" for key in plistlib.loads(data) if key.startswith(SAMPLE_KEYS))
        else:
            found.update(f"type {name}" for name in SAMPLE_TYPES if name.encode() in data)
    return sorted(found)


class AppStore:
    def __init__(self, call, mask, bundle_id, sleep=time.sleep, accept_another_in_review=False):
        """`call` runs `asc` with the given arguments and returns its JSON; `mask` hides values."""
        self.accept_another_in_review = accept_another_in_review
        self.accepted = None
        self.call = call
        self.mask = mask
        self.bundle_id = bundle_id
        self.sleep = sleep
        self.app = None
        self.group = None

    def find(self):
        """Resolves the app and the tester group. Reads only."""
        apps = self.call(["apps", "list", "--bundle-id", self.bundle_id])["data"]
        if len(apps) != 1:
            raise Failure(f"Expected one app with the bundle id {self.bundle_id}, found {len(apps)}.")
        self.app = apps[0]["id"]
        self.mask(self.app)
        groups = [group for group in
                  self.call(["testflight", "groups", "list", "--app", self.app, "--name", GROUP])["data"]
                  if group["attributes"]["name"] == GROUP]
        if len(groups) != 1:
            raise Failure(f"Expected one TestFlight group named {GROUP}, found {len(groups)}.")
        self.group = groups[0]
        self.mask(self.group["id"])

    def builds_numbered(self, version, build):
        builds = self.call(["builds", "list", "--app", self.app, "--version", version, "--build-number", build,
                            "--platform", "IOS", "--processing-state", "all"])["data"]
        for each in builds:
            self.mask(each["id"])
        return [each["id"] for each in builds]

    def refuse_if_another_in_review(self, version, build):
        """Refuses to send while another build waits for Apple, unless the run accepts that.

        App Store Connect takes one submission per version at a time, and a rejection can follow a
        second one, so sending past it is the caller's choice.
        """
        own = self.builds_numbered(version, build)
        waiting = self.call(["builds", "list", "--app", self.app, "--beta-review-state",
                             "WAITING_FOR_REVIEW,IN_REVIEW", "--paginate"])["data"]
        others = [each for each in waiting if each["id"] not in own]
        if others:
            numbers = ", ".join(each["attributes"]["version"] for each in others)
            if self.accept_another_in_review:
                if self.accepted != numbers:
                    self.accepted = numbers
                    print(f"Build {numbers} is still waiting for or in Beta App Review. "
                          "Accepted for this run (accept_another_in_review): sending anyway.")
                return own
            raise Failure(f"Build {numbers} is still waiting for or in Beta App Review. "
                          "Nothing was sent: run again after Apple answers.")
        return own

    def external_state(self, build_id):
        detail = self.call(["builds", "build-beta-detail", "view", "--build-id", build_id])
        return detail["data"]["attributes"].get("externalBuildState") or "unknown"

    def in_group(self, build_id):
        listed = self.call(["testflight", "groups", "list", "--build-id", build_id])
        return any(group["id"] == self.group["id"] for group in listed["groups"])

    def disable_auto_notify(self, build_id):
        """Testers are not told on approval: announcing a build is done by hand in App Store Connect."""
        detail = self.call(["builds", "build-beta-detail", "view", "--build-id", build_id])["data"]
        if detail["attributes"].get("autoNotifyEnabled") is False:
            return
        self.mask(detail["id"])
        body = {"data": {"type": "buildBetaDetails", "id": detail["id"],
                         "attributes": {"autoNotifyEnabled": False}}}
        answer = self.call(["api", "PATCH", f"/v1/buildBetaDetails/{detail['id']}", "--confirm",
                            "--body", json.dumps(body)])
        if answer["data"]["attributes"].get("autoNotifyEnabled") is not False:
            raise Failure("Automatic tester notification is still on. The build was not submitted.")

    def set_notes(self, build_id, notes):
        """Writes What to Test in every language the build has. `asc` reads the text from the environment."""
        localizations = self.call(["builds", "test-notes", "list", "--build-id", build_id])["data"]
        if not localizations:
            self.call(["builds", "test-notes", "create", "--build-id", build_id, "--locale", NOTES_LOCALE,
                       "--whats-new", "@env:WHAT_TO_TEST"])
        for localization in localizations:
            self.mask(localization["id"])
            if localization["attributes"].get("whatsNew") != notes:
                self.call(["builds", "test-notes", "update", "--localization-id", localization["id"],
                           "--whats-new", "@env:WHAT_TO_TEST"])

    def send(self, ipa, version, build, notes):
        """Uploads the .ipa and takes the build to the group. Safe to run again: done steps are skipped."""
        if self.refuse_if_another_in_review(version, build):
            print(f"Build {build} of {version} is already in App Store Connect: not uploading it again. "
                  "The build there is the one that goes on.")
        else:
            print(f"Uploading {version} ({build})", flush=True)
            # `skip`: an upload Apple already accepted but does not list as a build yet sends nothing.
            self.call(["builds", "upload", "--app", self.app, "--ipa", ipa, "--if-exists", "skip"])
        print("Waiting for App Store Connect to process the build", flush=True)
        self.call(["builds", "wait", "--app", self.app, "--build-number", build, "--version", version,
                   "--platform", "IOS", "--timeout", "40m", "--fail-on-invalid"])
        matches = self.builds_numbered(version, build)
        if len(matches) != 1:
            raise Failure(f"Expected one processed build {build} of {version}, found {len(matches)}.")
        self.distribute(matches[0], version, build, notes)

    def distribute(self, build_id, version, build, notes):
        state = self.external_state(build_id)
        for _ in range(20):
            if state != "PROCESSING":
                break
            self.sleep(30)
            state = self.external_state(build_id)
        member = self.in_group(build_id)
        if state in IN_REVIEW:
            if not member:
                raise Failure(f"The build is in Beta App Review but not in {GROUP}: add it after Apple answers.")
            print(f"Already in {GROUP} and in Beta App Review.")
            return
        if state != NEEDS_SUBMISSION and state not in TESTABLE:
            raise Failure(f"The build cannot go to {GROUP} from the state {state}.")
        self.set_notes(build_id, notes)
        # Before the group and the submission: either one can be what notifies.
        self.disable_auto_notify(build_id)
        submit = state == NEEDS_SUBMISSION and not self.group["attributes"]["isInternalGroup"]
        if submit:
            self.refuse_if_another_in_review(version, build)
        if not member:
            arguments = ["builds", "add-groups", "--build-id", build_id, "--group", self.group["id"]]
            self.call(arguments + (["--submit", "--confirm"] if submit else []))
        elif submit:
            self.call(["testflight", "review", "submit", "--build-id", build_id, "--confirm"])
        print(f"Build {build} of {version} is in {GROUP}; external state: {self.external_state(build_id)}.")
