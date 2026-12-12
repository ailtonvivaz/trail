import unittest

import ci_pins as ci


def pin(identity="example"):
    return {"identity": identity, "kind": "remoteSourceControl",
            "location": f"https://example.com/{identity}",
            "state": {"version": "1.2.3", "revision": "a" * 40}}


class PinTests(unittest.TestCase):
    def test_order_manifest_hash_and_optional_git_suffix_do_not_change_the_pins(self):
        root = {"originHash": "one", "pins": [pin(), pin("other")]}
        other = {"originHash": "two", "pins": [pin("other"), pin()]}
        other["pins"][1]["location"] += ".git"
        self.assertEqual(ci.check(root, other), 2)

    def test_both_sides_of_a_missing_or_renamed_package_are_reported(self):
        with self.assertRaises(ValueError) as error:
            ci.check({"pins": [pin("one")]}, {"pins": [pin("two")]})
        self.assertEqual(str(error.exception).splitlines()[1:],
                         ["one missing from Executables/Package.resolved", "two missing from Package.resolved"])

    def test_independent_changes_to_the_source_or_version_fail(self):
        for field, value in [("kind", "localSourceControl"), ("location", "https://example.com/Example"),
                             ("version", "1.2.4"), ("revision", "b" * 40)]:
            with self.subTest(field=field):
                changed = pin()
                target = changed if field in changed else changed["state"]
                target[field] = value
                with self.assertRaisesRegex(ValueError, f"example differs in {field}"):
                    ci.check({"pins": [pin()]}, {"pins": [changed]})

    def test_matching_malformed_lockfiles_cannot_pass(self):
        for document in [None, {}, {"pins": []}, {"pins": {}}, {"pins": [None]},
                         {"pins": [pin(), pin()]}, {"pins": [pin("")]}]:
            with self.subTest(document=document), self.assertRaises(ValueError):
                ci.check(document, document)

    def test_incomplete_or_invalid_pin_reports_the_file_and_field(self):
        for field, value in [("kind", None), ("location", " "), ("state", []),
                             ("revision", "z" * 40), ("version", 123), ("revision", "abc")]:
            with self.subTest(field=field):
                broken = pin()
                target = broken if field in broken else broken["state"]
                target[field] = value
                with self.assertRaisesRegex(ValueError, f"Executables/Package.resolved .*{field} for example"):
                    ci.check({"pins": [pin()]}, {"pins": [broken]})


if __name__ == "__main__":
    unittest.main()
