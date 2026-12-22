import datetime
import unittest

import remote_testflight as remote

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
        self.assertEqual(remote.missing_secrets(environment, in_actions=True),
                         ["TESTFLIGHT_PROVISIONING_PROFILE", "TESTFLIGHT_CERTIFICATE_PASSWORD"])
        # On a Mac the keychain already holds the identity.
        self.assertEqual(remote.missing_secrets({"TESTFLIGHT_PROVISIONING_PROFILE": "value"}, in_actions=False), [])

    def test_signing_is_refused_outside_the_default_branch(self):
        remote.check_ref("refs/heads/main", "main")
        for ref, branch in [("refs/heads/feature", "main"), ("refs/tags/main", "main"), ("refs/heads/", "")]:
            with self.subTest(ref=ref), self.assertRaises(remote.Failure):
                remote.check_ref(ref, branch)


class SigningTests(unittest.TestCase):
    def test_only_a_current_app_store_profile_of_the_app_is_accepted(self):
        self.assertEqual(remote.check_profile(profile(), NOW)[0], TEAM)
        for changes in [{"ProvisionedDevices": ["x"]}, {"ProvisionsAllDevices": True}, {"ExpirationDate": NOW},
                        {"Entitlements": {"application-identifier": f"{TEAM}.*"}}]:
            with self.subTest(changes=changes), self.assertRaises(remote.Failure):
                remote.check_profile(profile(**changes), NOW)

    def test_a_debuggable_or_incomplete_signature_is_refused(self):
        wanted = {"com.apple.developer.associated-domains": ["applinks:example.com"]}
        signed = {**wanted, "application-identifier": f"{TEAM}.app.vivaz.Trail",
                  "com.apple.developer.team-identifier": TEAM, "beta-reports-active": True}
        remote.check_entitlements(signed, wanted, TEAM)
        for changed in [{**signed, "get-task-allow": True},
                        {k: v for k, v in signed.items() if k not in wanted}]:
            with self.assertRaises(remote.Failure):
                remote.check_entitlements(changed, wanted, TEAM)

    def test_failure_output_carries_no_team_identity_or_profile(self):
        uuid = "-".join("0" * size for size in (8, 4, 4, 4, 12))
        line = f'error: "Apple Distribution: Ada ({TEAM})" profile Example {uuid}'
        cleaned = remote.redact(line, ["Example"])
        for private in (TEAM, "Ada", "Example", "00000000"):
            self.assertNotIn(private, cleaned)


if __name__ == "__main__":
    unittest.main()
