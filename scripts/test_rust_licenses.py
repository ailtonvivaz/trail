import importlib.util
import os
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("rust_licenses", os.path.join(HERE, "generate-rust-licenses.py"))
rl = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rl)

MIT = """MIT License

Copyright (c) 2020 %s

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction."""


def crate(name, license="MIT", texts=(), **other):
    return dict(dict(name=name, version="1.0.0", license=license, authors=["Ada <ada>"], repository=None,
                     platforms=["Linux", "Windows", "macOS"], texts=list(texts), declined=[]), **other)


class RustLicensesTests(unittest.TestCase):
    def test_the_committed_file_matches_cargo_lock(self):
        self.assertTrue(rl.lock_is_current(), "Run scripts/generate-rust-licenses.py and commit rust/THIRD_PARTY_LICENSES.txt.")

    def test_the_most_permissive_choice_is_taken(self):
        for expression, chosen in {
            "MIT": ("MIT",),
            "Apache-2.0 OR MIT": ("MIT",),
            "MIT/Apache-2.0": ("MIT",),
            "GPL-2.0 OR BSD-3-Clause": ("BSD-3-Clause",),
            "(MIT OR Apache-2.0) AND Unicode-3.0": ("MIT", "Unicode-3.0"),
            "Apache-2.0 WITH LLVM-exception OR Apache-2.0": ("Apache-2.0",),
            "ISC AND (Apache-2.0 OR ISC)": ("ISC",),
        }.items():
            self.assertEqual(rl.choose(expression), chosen, expression)

    def test_a_license_trail_does_not_accept_stops_the_run_and_names_the_crate(self):
        for expression in ("GPL-3.0", "MIT AND LGPL-2.1", "MPL-2.0 OR AGPL-3.0", "", None):
            with self.assertRaisesRegex(rl.LicenseError, "^ada 1.0.0: "):
                rl.describe([crate("ada", expression)])

    def test_crates_with_the_same_text_share_it_and_keep_their_holders(self):
        document = rl.describe([
            crate("one", texts=[("LICENSE", MIT % "Ada")]),
            crate("two", texts=[("LICENSE-MIT", MIT % "Grace")], platforms=["macOS"]),
            crate("three"),
        ])
        self.assertIn("* one 1.0.0 - MIT - Copyright (c) 2020 Ada\n", document)
        self.assertIn("* two 1.0.0 - MIT - Copyright (c) 2020 Grace (macOS only)\n", document)
        self.assertIn("* three 1.0.0 - MIT - Ada (crate authors; no copyright line in the package)\n", document)
        self.assertIn("\nMIT (one 1.0.0, two 1.0.0, three 1.0.0)\n", document)
        self.assertEqual(document.count("Permission is hereby granted"), 1)

    def test_a_text_that_is_not_one_plain_license_stays_whole(self):
        text = "Parts are by others.\n\n" + MIT % "Ada"
        self.assertIn(text, rl.describe([crate("one", texts=[("LICENSE", text)])]))

    def test_a_license_no_package_carries_stops_the_run(self):
        with self.assertRaisesRegex(rl.LicenseError, "no package carries the text of Zlib"):
            rl.describe([crate("one", "Zlib")])

    def test_only_the_files_of_the_license_taken_apply(self):
        with tempfile.TemporaryDirectory() as folder:
            for path in ("LICENSE-MIT", "LICENSE-APACHE", "upstream/LICENSE", "tests/LICENSE", "src/license.rs"):
                os.makedirs(os.path.dirname(os.path.join(folder, path)), exist_ok=True)
                with open(os.path.join(folder, path), "w", encoding="utf-8") as file:
                    file.write(path)
            texts, declined = rl.package_texts(folder, ("MIT",))
        self.assertEqual([path for path, _ in texts], ["LICENSE-MIT", os.path.join("upstream", "LICENSE")])
        self.assertEqual(declined, ["LICENSE-APACHE"])

    def test_the_digest_follows_external_packages_only(self):
        def digest(own, external):
            with tempfile.NamedTemporaryFile("w", suffix=".lock") as file:
                file.write('version = 4\n\n[[package]]\nname = "trail-cli"\nversion = "%s"\n\n[[package]]\nname = "serde"\n'
                           'version = "%s"\nsource = "registry"\nchecksum = "aa"\n' % (own, external))
                file.flush()
                return rl.lock_digest(file.name)
        self.assertEqual(digest("1.0.0", "1.0.0"), digest("2.0.0", "1.0.0"))
        self.assertNotEqual(digest("1.0.0", "1.0.0"), digest("1.0.0", "1.0.1"))


if __name__ == "__main__":
    unittest.main()
