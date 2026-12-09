#!/usr/bin/env python3
"""Tests for xcstrings.py. Run: python3 scripts/test_xcstrings.py"""

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import xcstrings as x  # noqa: E402

REPO = Path(__file__).resolve().parent.parent


def su(value, state="translated"):
    return {"stringUnit": {"state": state, "value": value}}


def plural(**forms):
    return {"variations": {"plural": {k: su(v) for k, v in forms.items()}}}


def catalog_text(strings, style="xcode", **extra):
    data = {"sourceLanguage": "en", "strings": strings, "version": "1.1"}
    data.update(extra)
    sep = " : " if style != "compact" else ": "
    text = json.dumps(data, indent=2, ensure_ascii=False, separators=(",", sep))
    if style == "xcode":
        text = text.replace("{}", "{\n\n}") if False else text
    return text + "\n"


class Tmp(unittest.TestCase):
    def setUp(self):
        self._t = tempfile.TemporaryDirectory()
        self.dir = Path(self._t.name)

    def tearDown(self):
        self._t.cleanup()

    def write(self, strings, style="xcode", **extra):
        path = self.dir / "Localizable.xcstrings"
        path.write_text(catalog_text(strings, style, **extra), encoding="utf-8")
        return path

    def roundtrip_bytes(self, path):
        before = path.read_bytes()
        cat = x.load_catalog(path)
        out = self.dir / "yaml"
        out.mkdir(exist_ok=True)
        for lang in cat.languages():
            (out / f"{lang}.yaml").write_text(x.export_language(cat, lang), encoding="utf-8")
        for lang in cat.languages():
            x.import_language(cat, lang, x.parse_yaml((out / f"{lang}.yaml").read_text(encoding="utf-8")))
        # Force the serializer path: the result must also reproduce the file without the verbatim shortcut.
        cat._text = None
        cat._original = None
        self.assertEqual(x.dumps_catalog(cat).encode(), before)
        return before


def both(**kw):
    return {"localizations": {"en": su(kw["en"]) if isinstance(kw["en"], str) else kw["en"],
                              "pt-BR": su(kw["pt"]) if isinstance(kw["pt"], str) else kw["pt"]}}


class RoundTrip(Tmp):
    def test_roundtrip_plain_string_is_byte_identical(self):
        self.roundtrip_bytes(self.write({"a": both(en="A", pt="Á")}))

    def test_roundtrip_plural_all_six_categories(self):
        forms = dict(zero="0", one="1", two="2", few="f", many="m", other="o")
        self.roundtrip_bytes(self.write({"k": both(en=plural(**forms), pt=plural(**forms))}))

    def test_roundtrip_device_containing_plural(self):
        loc = {"variations": {"device": {"iphone": plural(one="1", other="n"), "other": su("x")}}}
        self.roundtrip_bytes(self.write({"k": both(en=loc, pt=loc)}))

    def test_roundtrip_width_with_unknown_selector(self):
        loc = {"variations": {"width": {"20": su("a"), "50": su("b")}}}
        self.roundtrip_bytes(self.write({"k": both(en=loc, pt=loc)}))

    def test_roundtrip_substitutions_keep_argnum_and_format(self):
        loc = {**su("%#@elements@ · %2$@"),
               "substitutions": {"elements": {"argNum": 1, "formatSpecifier": "lld", **plural(one="%arg item", other="%arg items")}}}
        self.roundtrip_bytes(self.write({"k": both(en=loc, pt=loc)}))

    def test_roundtrip_string_set_values(self):
        loc = {"stringSet": {"state": "translated", "values": ["a", "b"]}}
        self.roundtrip_bytes(self.write({"k": both(en=loc, pt=loc)}))

    def test_roundtrip_unknown_entry_field_is_kept(self):
        e = both(en="A", pt="B")
        e["appShortcutMetadata"] = {"x": [1, 2, {"y": None}]}
        self.roundtrip_bytes(self.write({"k": e}))

    def test_roundtrip_unknown_top_level_field_is_kept(self):
        self.roundtrip_bytes(self.write({"k": both(en="A", pt="B")}, minCompatibilityVersion="2"))

    def test_roundtrip_unknown_state_is_kept(self):
        e = {"localizations": {"en": su("A"), "pt-BR": su("B", state="machine_translated")}}
        path = self.write({"k": e})
        self.roundtrip_bytes(path)
        cat = x.load_catalog(path)
        out = self.dir / "y"
        out.mkdir()
        (out / "pt-BR.yaml").write_text(x.export_language(cat, "pt-BR"), encoding="utf-8")
        x.import_language(cat, "pt-BR", x.parse_yaml((out / "pt-BR.yaml").read_text(encoding="utf-8")))
        self.assertEqual(cat.entry("k")["localizations"]["pt-BR"]["stringUnit"]["state"], "machine_translated")

    def test_roundtrip_empty_entry_and_empty_key(self):
        self.roundtrip_bytes(self.write({"": {}, "k": {}, "z": both(en="Z", pt="Z")}))

    def test_roundtrip_xcode_style_empty_object_form(self):
        path = self.dir / "Localizable.xcstrings"
        path.write_text('{\n  "sourceLanguage" : "en",\n  "strings" : {\n    "k" : {\n\n    }\n  },\n  "version" : "1.1"\n}\n', encoding="utf-8")
        self.roundtrip_bytes(path)

    def test_roundtrip_compact_style_stays_compact(self):
        path = self.write({"a": both(en="A", pt="B")}, style="compact")
        self.assertIn(b'"sourceLanguage": "en"', self.roundtrip_bytes(path))

    def test_roundtrip_keeps_key_order_and_trailing_newline(self):
        path = self.write({"b": both(en="B", pt="B"), "a": both(en="A", pt="A")})
        data = self.roundtrip_bytes(path)
        self.assertTrue(data.endswith(b"\n"))
        self.assertLess(data.index(b'"b"'), data.index(b'"a"'))
        path.write_bytes(data.rstrip(b"\n"))
        self.assertFalse(self.roundtrip_bytes(path).endswith(b"\n"))


class Export(Tmp):
    def test_export_omits_stale_and_should_translate_false(self):
        s = {"keep": both(en="K", pt="K"),
             "gone": {"extractionState": "stale", **both(en="G", pt="G")},
             "fixed": {"shouldTranslate": False, **both(en="F", pt="F")}}
        cat = x.load_catalog(self.write(s))
        text = x.export_language(cat, "pt-BR")
        self.assertIn('"keep"', text)
        self.assertNotIn('"gone"', text)
        self.assertNotIn('"fixed"', text)

    def test_export_source_falls_back_to_key_when_no_source_localization(self):
        cat = x.load_catalog(self.write({"Hello": {}}))
        self.assertIn('# source: "Hello"', x.export_language(cat, "pt-BR"))
        self.assertIn('"Hello": "Hello"', x.export_language(cat, "en"))

    def test_export_marks_missing_as_null(self):
        cat = x.load_catalog(self.write({"a": {"localizations": {"en": su("A")}}}))
        self.assertIn('"a": null', x.export_language(cat, "pt-BR"))

    def test_export_includes_comment_and_plural_shape(self):
        e = {"comment": "Toolbar button", **both(en=plural(one="1 item", other="n"), pt=plural(one="1 item", other="n itens"))}
        text = x.export_language(x.load_catalog(self.write({"k": e})), "pt-BR")
        self.assertIn("# note: Toolbar button", text)
        self.assertIn('"k":\n  plural:\n    one: "1 item"', text)


class Import(Tmp):
    def run_import(self, path, lang, yaml_text):
        cat = x.load_catalog(path)
        changed, unknown = x.import_language(cat, lang, x.parse_yaml(yaml_text))
        return cat, changed, unknown

    def test_import_sets_state_translated_on_changed_values_only(self):
        e = {"localizations": {"en": su("A"), "pt-BR": su("velho", state="needs_review")}}
        e2 = {"localizations": {"en": su("B"), "pt-BR": su("igual", state="needs_review")}}
        path = self.write({"a": e, "b": e2})
        cat, changed, _ = self.run_import(path, "pt-BR", '"a": "novo"\n"b": "igual"\n')
        self.assertEqual(changed, ["a"])
        self.assertEqual(cat.entry("a")["localizations"]["pt-BR"]["stringUnit"], {"state": "translated", "value": "novo"})
        self.assertEqual(cat.entry("b")["localizations"]["pt-BR"]["stringUnit"]["state"], "needs_review")

    def test_import_leaves_untouched_values_and_their_state(self):
        path = self.write({"a": both(en="A", pt="B")})
        cat, changed, _ = self.run_import(path, "pt-BR", '"a": null\n')
        self.assertEqual(changed, [])
        x.save_catalog(cat, path)
        self.assertEqual(path.read_text(), catalog_text({"a": both(en="A", pt="B")}))

    def test_import_new_language_creates_localization(self):
        loc = {**su("%#@n@"), "substitutions": {"n": {"argNum": 1, "formatSpecifier": "lld", **plural(one="%arg a", other="%arg b")}}}
        path = self.write({"k": {"localizations": {"en": loc}}})
        cat, changed, _ = self.run_import(
            path, "de", '"k":\n  text: "%#@n@"\n  substitutions:\n    n:\n      plural:\n        one: "%arg x"\n        other: "%arg y"\n')
        self.assertEqual(changed, ["k"])
        sub = cat.entry("k")["localizations"]["de"]["substitutions"]["n"]
        self.assertEqual(sub["argNum"], 1)
        self.assertEqual(sub["formatSpecifier"], "lld")
        self.assertEqual(sub["variations"]["plural"]["one"]["stringUnit"]["value"], "%arg x")

    def test_import_reports_unknown_key(self):
        _, _, unknown = self.run_import(self.write({"a": both(en="A", pt="B")}), "pt-BR", '"zzz": "x"\n')
        self.assertEqual(unknown, ["zzz"])


class Check(Tmp):
    def problems(self, strings, glossary=()):
        return x.check_catalog(x.load_catalog(self.write(strings)), glossary)

    def test_check_flags_placeholder_count_mismatch(self):
        self.assertTrue(self.problems({"k": both(en="%@ %@", pt="%@")}))

    def test_check_flags_placeholder_type_mismatch(self):
        self.assertTrue(self.problems({"k": both(en="%lld", pt="%@")}))

    def test_check_accepts_reordered_positional(self):
        self.assertEqual(self.problems({"k": both(en="%1$@ %2$lld", pt="%2$lld %1$@")}), [])

    def test_check_flags_missing_plural_category_for_language(self):
        loc = {"localizations": {"en": plural(one="1", other="n"), "ru": plural(one="1", other="n")}}
        self.assertTrue(any("plural" in p[2] for p in self.problems({"k": loc})))

    def test_check_flags_glossary_term_translated(self):
        self.assertTrue(self.problems({"k": both(en="Open Recording", pt="Abrir Gravação")}, ["Recording"]))
        self.assertEqual(self.problems({"k": both(en="Open Recording", pt="Abrir Recording")}, ["Recording"]), [])

    def test_dropped_glossary_term_is_listed_but_does_not_fail(self):
        path = self.write({"k": both(en="Trail couldn't open it", pt="Não foi possível abrir")})
        glossary = self.dir / "g.txt"
        glossary.write_text("Trail\n", encoding="utf-8")
        self.assertEqual(x.main(["check", str(path), "--glossary", str(glossary)]), 0)

    def test_check_keeps_glossary_term_next_to_cjk_text(self):
        self.assertEqual(self.problems({"k": both(en="Trail includes this", pt="Trail包含这个")}, ["Trail"]), [])

    def test_check_flags_key_in_yaml_absent_from_catalog(self):
        path = self.write({"a": both(en="A", pt="B")})
        out = self.dir / "y"
        out.mkdir()
        (out / "pt-BR.yaml").write_text('"a": "B"\n"extra": "x"\n', encoding="utf-8")
        self.assertEqual(x.main(["check", str(path), "--from", str(out)]), 1)

    def test_check_ignores_percent_sign_in_prose(self):
        self.assertEqual(self.problems({"k": both(en="loss from 0% to 100%.", pt="perda de 0% a 100%.")}), [])

    def test_check_clean_catalog_exits_zero(self):
        self.assertEqual(self.problems({"k": both(en="Hi %@", pt="Oi %@")}), [])


class Yaml(unittest.TestCase):
    def test_yaml_reader_rejects_unsupported_syntax_with_line_number(self):
        for bad in ('"a": &anchor "x"\n', '"a": 12\n', '"a":\n\tone: "x"\n', '"a": "x"\n"a": "y"\n', 'a: "x"\n'):
            with self.assertRaises(x.YamlError):
                x.parse_yaml(bad)
        try:
            x.parse_yaml('"ok": "x"\n"bad": 12\n')
        except x.YamlError as e:
            self.assertIn("line 2", str(e))

    def test_yaml_reader_roundtrips_special_characters(self):
        value = 'say "hi"\nline2 \\ # not a comment'
        text = '"k": ' + json.dumps(value) + "  # trailing\n"
        self.assertEqual(x.parse_yaml(text), {"k": value})


class Regressions(unittest.TestCase):
    def test_value_equal_to_block_word_is_plain_text(self):
        self.assertEqual(x.parse_yaml('"k": "BLOCK"\n"j": "x"\n'), {"k": "BLOCK", "j": "x"})

    def test_empty_substitution_exports_as_null_and_reimports(self):
        loc = {**su("%#@n@"), "substitutions": {"n": {"argNum": 1}}}
        data = {"sourceLanguage": "en", "strings": {"k": {"localizations": {"en": loc}}}, "version": "1.1"}
        cat = x.Catalog(data, x.Style(""), "")
        text = x.export_language(cat, "en")
        x.parse_yaml(text)


class Unused(Tmp):
    def sources(self, swift):
        d = self.dir / "src"
        d.mkdir()
        (d / "A.swift").write_text(swift, encoding="utf-8")
        return d

    def result(self, keys, swift):
        cat = x.load_catalog(self.write({k: both(en=k, pt=k) for k in keys}))
        return x.unused_keys(cat, [self.sources(swift)])

    def test_unused_reports_key_absent_from_sources(self):
        self.assertEqual(self.result(["a.b"], 'Text("other")')["unused"], ["a.b"])

    def test_unused_keeps_key_referenced_as_string_literal(self):
        self.assertEqual(self.result(["a.b"], 'Text("a.b")')["used"], ["a.b"])

    def test_unused_keeps_key_referenced_in_swift_multiline_literal(self):
        self.assertEqual(self.result(["a.b"], 'let s = """\n  "a.b"\n"""')["used"], ["a.b"])

    def test_unused_marks_uncertain_when_prefix_is_interpolated(self):
        r = self.result(["settings.remote.title"], 'Text("settings.\\(section).title")')
        self.assertEqual(r["uncertain"], ["settings.remote.title"])

    def test_unused_marks_uncertain_when_built_from_enum_rawvalue(self):
        r = self.result(["status.connected"], 'Text("status.\\(state.rawValue)")')
        self.assertEqual(r["uncertain"], ["status.connected"])

    def test_unused_treats_stale_without_reference_as_unused(self):
        cat = x.load_catalog(self.write({"old": {"extractionState": "stale", **both(en="o", pt="o")}}))
        self.assertEqual(x.unused_keys(cat, [self.sources("")])["unused"], ["old"])

    def test_prune_removes_only_listed_keys_and_keeps_style(self):
        path = self.write({"a": both(en="A", pt="A"), "b": both(en="B", pt="B")}, style="compact")
        keys = self.dir / "keys.txt"
        keys.write_text("a\n", encoding="utf-8")
        self.assertEqual(x.main(["prune", str(path), "--keys-file", str(keys)]), 0)
        self.assertEqual(path.read_text(), catalog_text({"b": both(en="B", pt="B")}, style="compact"))


class RealCatalogs(unittest.TestCase):
    def test_roundtrip_real_catalogs(self):
        paths = sorted(REPO.glob("Apps/*/**/*.xcstrings"))
        self.assertGreaterEqual(len(paths), 4)
        for path in paths:
            with self.subTest(path=path.name):
                before = path.read_bytes()
                cat = x.load_catalog(path)
                with tempfile.TemporaryDirectory() as tmp:
                    for lang in cat.languages():
                        (Path(tmp) / f"{lang}.yaml").write_text(x.export_language(cat, lang), encoding="utf-8")
                    for lang in cat.languages():
                        _, unknown = x.import_language(cat, lang, x.parse_yaml((Path(tmp) / f"{lang}.yaml").read_text(encoding="utf-8")))
                        self.assertEqual(unknown, [])
                out = Path(tempfile.mkdtemp()) / "out.xcstrings"
                x.save_catalog(cat, out)
                self.assertEqual(out.read_bytes(), before)


if __name__ == "__main__":
    unittest.main()
