import contextlib
import datetime
import io
import json
from pathlib import Path
import plistlib
import tempfile
import unittest

import mobile_testflight as mobile
import mobile_testflight_store as store

TEAM = "A1B2C3D4E5"
NOW = datetime.datetime(2000, 1, 1)


def profile(**changes):
    return {"TeamIdentifier": [TEAM], "Name": "Example", "UUID": "00000000-0000-0000-0000-000000000000",
            "ExpirationDate": NOW + datetime.timedelta(days=1),
            "Entitlements": {"application-identifier": f"{TEAM}.app.vivaz.Trail",
                             "com.apple.developer.associated-domains": "*"},
            **changes}


class PreflightTests(unittest.TestCase):
    def test_every_missing_secret_is_named_without_the_values(self):
        environment = {"TESTFLIGHT_CERTIFICATE": "value", "TESTFLIGHT_CERTIFICATE_PASSWORD": " "}
        self.assertEqual(mobile.missing_secrets(environment, in_actions=True),
                         ["TESTFLIGHT_PROVISIONING_PROFILE", "TESTFLIGHT_CERTIFICATE_PASSWORD"])
        # On a Mac the keychain already holds the identity.
        self.assertEqual(mobile.missing_secrets({"TESTFLIGHT_PROVISIONING_PROFILE": "value"}, in_actions=False), [])

    def test_signing_is_refused_outside_the_default_branch(self):
        mobile.check_ref("refs/heads/main", "main")
        for ref, branch in [("refs/heads/feature", "main"), ("refs/tags/main", "main"), ("refs/heads/", "")]:
            with self.subTest(ref=ref), self.assertRaises(mobile.Failure):
                mobile.check_ref(ref, branch)


class ReleasedMacTests(unittest.TestCase):
    def test_a_mobile_app_of_another_protocol_than_the_released_mac_is_not_sent(self):
        source = "public static let current = TrailProtocolVersion(major: 0, minor: {})"
        mobile.check_protocol(source.format(5), source.format(5), "v1.0.0")
        with self.assertRaisesRegex(mobile.Failure, "protocol 0.6 .* v1.0.0 speaks 0.5"):
            mobile.check_protocol(source.format(6), source.format(5), "v1.0.0")


class SigningTests(unittest.TestCase):
    def test_only_a_current_app_store_profile_of_the_app_is_accepted(self):
        self.assertEqual(mobile.check_profile(profile(), NOW)[0], TEAM)
        for changes in [{"ProvisionedDevices": ["x"]}, {"ProvisionsAllDevices": True}, {"ExpirationDate": NOW},
                        {"Entitlements": {"application-identifier": f"{TEAM}.*"}}]:
            with self.subTest(changes=changes), self.assertRaises(mobile.Failure):
                mobile.check_profile(profile(**changes), NOW)

    def test_a_debuggable_or_incomplete_signature_is_refused(self):
        wanted = {"com.apple.developer.associated-domains": ["applinks:example.com"]}
        signed = {**wanted, "application-identifier": f"{TEAM}.app.vivaz.Trail",
                  "com.apple.developer.team-identifier": TEAM, "beta-reports-active": True}
        mobile.check_entitlements(signed, wanted, TEAM)
        for changed in [{**signed, "get-task-allow": True},
                        {k: v for k, v in signed.items() if k not in wanted}]:
            with self.assertRaises(mobile.Failure):
                mobile.check_entitlements(changed, wanted, TEAM)

    def test_failure_output_carries_no_team_identity_or_profile(self):
        uuid = "-".join("0" * size for size in (8, 4, 4, 4, 12))
        line = f'error: "Apple Distribution: Ada ({TEAM})" profile Example {uuid}'
        cleaned = mobile.redact(line, ["Example"])
        for private in (TEAM, "Ada", "Example", "00000000"):
            self.assertNotIn(private, cleaned)


class FakeAppStoreConnect:
    """Answers the `asc` commands from a few facts, and records the ones that change something."""

    def __init__(self, state="READY_FOR_BETA_SUBMISSION", uploaded=False, in_group=False, waiting=(), notify=True):
        self.state, self.uploaded, self.in_group, self.waiting = state, uploaded, in_group, list(waiting)
        self.changes = []
        self.notify = notify

    def __call__(self, arguments):
        line = " ".join(str(part) for part in arguments)
        if line.startswith("apps list"):
            return {"data": [{"id": "app"}]}
        if line.startswith("testflight groups list --app"):
            return {"data": [{"id": "alpha", "attributes": {"name": "Alpha", "isInternalGroup": False}}]}
        if line.startswith("testflight groups list --build-id"):
            return {"groups": [{"id": "alpha"}] if self.in_group else []}
        if "--beta-review-state" in line:
            return {"data": [{"id": name, "attributes": {"version": "2"}} for name in self.waiting]}
        if line.startswith("builds list"):
            return {"data": [{"id": "own"}] if self.uploaded else []}
        if line.startswith("builds build-beta-detail"):
            return {"data": {"id": "detail", "attributes": {"externalBuildState": self.state,
                                                            "autoNotifyEnabled": self.notify}}}
        if line.startswith("api PATCH /v1/buildBetaDetails/detail --confirm"):
            self.notify = json.loads(arguments[-1])["data"]["attributes"]["autoNotifyEnabled"]
            self.changes.append("notify off" if self.notify is False else "notify on")
            return {"data": {"attributes": {"autoNotifyEnabled": self.notify}}}
        if line.startswith("builds test-notes list"):
            return {"data": []}
        if line.startswith("builds wait"):
            return {}
        self.changes.append(" ".join(str(part) for part in arguments[:3] if not str(part).startswith("-")))
        if line.startswith("builds upload"):
            self.uploaded = True
        return {}


def send(connect, **options):
    app_store = store.AppStore(connect, lambda *values: None, "app.example", sleep=lambda seconds: None, **options)
    with contextlib.redirect_stdout(io.StringIO()):
        app_store.find()
        app_store.send("app.ipa", "1.0.0", "7", "Try it.")
    return connect.changes


class SendTests(unittest.TestCase):
    def test_a_new_build_is_uploaded_noted_added_and_submitted(self):
        connect = FakeAppStoreConnect()
        self.assertEqual(send(connect), ["builds upload", "builds test-notes create", "notify off", "builds add-groups"])

    def test_running_again_sends_nothing_twice(self):
        connect = FakeAppStoreConnect("WAITING_FOR_BETA_REVIEW", uploaded=True, in_group=True, waiting=["own"])
        self.assertEqual(send(connect), [])
        # Added but never submitted: only the missing step runs.
        connect = FakeAppStoreConnect(uploaded=True, in_group=True)
        self.assertEqual(send(connect), ["builds test-notes create", "notify off", "testflight review submit"])

    def test_nothing_is_sent_while_another_build_is_in_review(self):
        connect = FakeAppStoreConnect(waiting=["other"])
        with self.assertRaisesRegex(store.Failure, "Build 2 is still waiting"):
            send(connect)
        self.assertEqual(connect.changes, [])

    def test_a_run_can_accept_another_build_in_review(self):
        connect = FakeAppStoreConnect(waiting=["other"])
        self.assertEqual(send(connect, accept_another_in_review=True),
                         ["builds upload", "builds test-notes create", "notify off", "builds add-groups"])

    def test_notification_already_off_is_left_alone(self):
        connect = FakeAppStoreConnect(notify=False)
        self.assertNotIn("notify off", send(connect))

    def test_sample_types_and_debug_text_are_found_in_a_built_app(self):
        with tempfile.TemporaryDirectory() as folder:
            app = Path(folder)
            (app / "App").write_bytes(b"\0MockDeviceScreen\0")
            (app / "en.lproj").mkdir()
            (app / "en.lproj/Localizable.strings").write_bytes(
                plistlib.dumps({"debug.states": "States", "device.title": "Device"}, fmt=plistlib.FMT_BINARY))
            self.assertEqual(store.release_leftovers(app), ["text key debug.states", "type MockDeviceScreen"])


if __name__ == "__main__":
    unittest.main()
