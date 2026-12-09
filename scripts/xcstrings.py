#!/usr/bin/env python3
"""xcstrings <-> YAML: lossless export, merge-style import and validation for String Catalogs.

Commands
  export    <catalog> --out <dir> [--lang L]...   one <lang>.yaml per language
  import    <catalog> --from <dir> [--lang L]...  merge translated values back (state: translated)
  check     <catalog> [--from <dir>] [--glossary F]
  roundtrip <catalog>                             export + import, exit 0 only if byte-identical
  unused    <catalog> --sources <dir>... [--json] keys with no reference in Swift sources
  prune     <catalog> --keys-file <path>          remove exactly the listed keys

Design 
  * A node is a text or a variation (dimension -> selector -> node). Plural, device, width and any
    nesting are handled by one recursive model; there is no fixed list of selectors.
  * Nothing unknown is lost: unrecognised fields, states, `version` and `extractionState` are opaque
    values carried through untouched. Import starts from the existing catalog and only changes the
    leaves whose YAML value differs from the current one.
  * The file is written back in the style it was read in (key/value separator, empty-object form,
    trailing newline, key order). A catalog that did not change is written back verbatim.
  * The YAML is a strict subset: every scalar is a JSON string (valid YAML), nesting is 2 spaces,
    `null` means "missing", `#` lines are context for the translator. Anything else is refused with
    the line number.

Xcode 27.2 facts, observed by opening and saving a decoy catalog (the editor rewrites the whole file
and validates on open):
  * Width variation selectors are numeric text ("20", "50"); `other` is rejected ("'other' is invalid
    for the type 'Width'"), so a width node has no `other` fallback.
  * `appShortcutMetadata` must be an array ("Expected array for key 'appShortcutMetadata'"); an
    empty array is dropped on save.
  * On save Xcode sorts `strings` keys by code point (the empty key, then uppercase, then lowercase)
    and sorts the top-level keys alphabetically. Unknown top-level fields, comments,
    `extractionState`, `machine_translated` states, extra languages and empty entries are kept.
  * A catalog with a `minCompatibilityVersion` the Xcode does not know is refused ("newer Xcode").
Anything else (dimension names, selectors) stays free text, which is the safe choice.
"""

import argparse
import copy
import json
import re
import sys
import tempfile
from pathlib import Path

# --------------------------------------------------------------------------------------------
# Catalog reading / writing with style preservation
# --------------------------------------------------------------------------------------------


class Style:
    def __init__(self, text):
        self.sep = " : " if '" : ' in text else ": "
        self.empty_xcode = bool(re.search(r"\{\n\n\s*\}", text))
        self.final_newline = text.endswith("\n")


class Catalog:
    def __init__(self, data, style, text):
        self.data = data
        self.style = style
        self._original = copy.deepcopy(data)
        self._text = text

    @property
    def strings(self):
        return self.data["strings"]

    @property
    def source_language(self):
        return self.data.get("sourceLanguage", "en")

    def keys(self):
        return list(self.strings.keys())

    def entry(self, key):
        return self.strings[key]

    def languages(self):
        langs = []
        for entry in self.strings.values():
            for lang in entry.get("localizations", {}):
                if lang not in langs:
                    langs.append(lang)
        if self.source_language not in langs:
            langs.insert(0, self.source_language)
        return langs


def load_catalog(path):
    text = Path(path).read_text(encoding="utf-8")
    data = json.loads(text)
    return Catalog(data, Style(text), text)


def _dump(value, style, depth):
    pad = "  " * (depth + 1)
    close = "  " * depth
    if isinstance(value, dict):
        if not value:
            return "{\n\n" + close + "}" if style.empty_xcode else "{}"
        items = [
            f"{pad}{json.dumps(k, ensure_ascii=False)}{style.sep}{_dump(v, style, depth + 1)}"
            for k, v in value.items()
        ]
        return "{\n" + ",\n".join(items) + "\n" + close + "}"
    if isinstance(value, list):
        if not value:
            return "[]"
        items = [f"{pad}{_dump(v, style, depth + 1)}" for v in value]
        return "[\n" + ",\n".join(items) + "\n" + close + "]"
    return json.dumps(value, ensure_ascii=False)


def dumps_catalog(catalog):
    out = _dump(catalog.data, catalog.style, 0)
    return out + ("\n" if catalog.style.final_newline else "")


def save_catalog(catalog, path):
    """Write the catalog; an unchanged catalog is written back byte for byte."""
    text = catalog._text if catalog.data == catalog._original else dumps_catalog(catalog)
    Path(path).write_text(text, encoding="utf-8")


# --------------------------------------------------------------------------------------------
# Localization <-> YAML node model
# node := str | list[str] | None | dict   (dict: `text`, `substitutions`, then dimensions)
# --------------------------------------------------------------------------------------------

RESERVED = ("text", "substitutions")


def loc_to_node(loc):
    """Localization dict -> node (None when the localization has no translatable content)."""
    if loc is None:
        return None
    node = {}
    if "stringUnit" in loc:
        node["text"] = loc["stringUnit"].get("value")
    if "stringSet" in loc:
        node["text"] = list(loc["stringSet"].get("values", []))
    subs = loc.get("substitutions")
    if subs:
        node["substitutions"] = {name: loc_to_node(sub) for name, sub in subs.items()}
    for dim, selectors in (loc.get("variations") or {}).items():
        node[dim] = {sel: loc_to_node(sub) for sel, sub in selectors.items()}
    if set(node) == {"text"}:
        return node["text"]
    return node or None


def _set_leaf(loc, value):
    """Set a text/stringSet leaf on loc; returns nothing, state becomes translated on change."""
    key = "stringSet" if isinstance(value, list) else "stringUnit"
    field = "values" if isinstance(value, list) else "value"
    other = "stringUnit" if key == "stringSet" else "stringSet"
    loc.pop(other, None)
    unit = loc.get(key)
    if unit is not None and unit.get(field) == value:
        return
    if unit is None:
        loc[key] = {"state": "translated", field: value}
    else:
        unit[field] = value
        unit["state"] = "translated"


def apply_node(loc, node, template):
    """Merge a YAML node into loc (mutating). `template` is the source localization, used only for
    structure (argNum, formatSpecifier) when a node is created from nothing."""
    if node is None:
        return
    if not isinstance(node, dict):
        _set_leaf(loc, node)
        return
    for key, value in node.items():
        if key == "text":
            if value is not None:
                _set_leaf(loc, value)
        elif key == "substitutions":
            subs = loc.setdefault("substitutions", {})
            tsubs = (template or {}).get("substitutions", {})
            for name, sub in value.items():
                target = subs.get(name)
                if target is None:
                    target = {k: v for k, v in tsubs.get(name, {}).items() if k not in ("variations", "stringUnit", "stringSet")}
                    subs[name] = target
                apply_node(target, sub, tsubs.get(name))
        else:
            dims = loc.setdefault("variations", {})
            tdim = ((template or {}).get("variations") or {}).get(key, {})
            selectors = dims.setdefault(key, {})
            for sel, sub in value.items():
                if sub is None:
                    continue
                target = selectors.setdefault(sel, {})
                apply_node(target, sub, tdim.get(sel))
            if not selectors:
                del dims[key]
    if "variations" in loc and not loc["variations"]:
        del loc["variations"]


def entry_is_exportable(entry):
    return entry.get("extractionState") != "stale" and entry.get("shouldTranslate", True) is not False


def effective_source(catalog, key):
    entry = catalog.entry(key)
    loc = entry.get("localizations", {}).get(catalog.source_language)
    node = loc_to_node(loc)
    return key if node is None else node


# --------------------------------------------------------------------------------------------
# YAML subset: writer and reader
# --------------------------------------------------------------------------------------------

BARE = re.compile(r"^[A-Za-z0-9_\-]+$")


def _ykey(k):
    return k if BARE.match(k) else json.dumps(k, ensure_ascii=False)


def _yvalue_lines(node, indent):
    pad = "  " * indent
    lines = []
    for k, v in node.items():
        if v is None or isinstance(v, (str, list)):
            lines.append(f"{pad}{_ykey(k)}: {json.dumps(v, ensure_ascii=False)}")
        else:
            lines.append(f"{pad}{_ykey(k)}:")
            lines.extend(_yvalue_lines(v, indent + 1))
    return lines


def _one_line(text):
    return " ".join(str(text).split())


def export_language(catalog, lang):
    source_lang = catalog.source_language
    out = []
    for key in catalog.keys():
        entry = catalog.entry(key)
        if not entry_is_exportable(entry):
            continue
        if lang != source_lang:
            src = effective_source(catalog, key)
            src_text = src if isinstance(src, str) else json.dumps(src, ensure_ascii=False)
            out.append(f"# source: {json.dumps(src_text, ensure_ascii=False)}")
        if entry.get("comment"):
            out.append(f"# note: {_one_line(entry['comment'])}")
        loc = entry.get("localizations", {}).get(lang)
        node = loc_to_node(loc)
        if node is None and lang == source_lang:
            node = key
        if node is None or isinstance(node, (str, list)):
            out.append(f"{json.dumps(key, ensure_ascii=False)}: {json.dumps(node, ensure_ascii=False)}")
        else:
            out.append(f"{json.dumps(key, ensure_ascii=False)}:")
            out.extend(_yvalue_lines(node, 1))
        out.append("")
    return "\n".join(out) + "\n"


class YamlError(Exception):
    pass


_decoder = json.JSONDecoder()
_BLOCK = object()


def _parse_key(text, lineno, allow_bare):
    if text.startswith('"'):
        try:
            key, end = _decoder.raw_decode(text)
        except ValueError:
            raise YamlError(f"line {lineno}: invalid quoted key")
        rest = text[end:]
        if not rest.startswith(":"):
            raise YamlError(f"line {lineno}: expected ':' after key")
        return key, rest[1:]
    if not allow_bare:
        raise YamlError(f"line {lineno}: top-level keys must be quoted strings")
    m = re.match(r"^([A-Za-z0-9_\-]+):(.*)$", text)
    if not m:
        raise YamlError(f"line {lineno}: unsupported syntax")
    return m.group(1), m.group(2)


def _parse_scalar(rest, lineno):
    rest = rest.strip()
    if rest == "":
        return _BLOCK
    if rest == "null" or rest.startswith("null #"):
        return None
    if rest[0] in '"[':
        try:
            value, end = _decoder.raw_decode(rest)
        except ValueError:
            raise YamlError(f"line {lineno}: invalid JSON scalar")
        tail = rest[end:].strip()
        if tail and not tail.startswith("#"):
            raise YamlError(f"line {lineno}: unexpected text after value")
        if isinstance(value, list) and not all(isinstance(v, str) for v in value):
            raise YamlError(f"line {lineno}: lists may only hold strings")
        return value
    raise YamlError(f"line {lineno}: unsupported syntax (values must be a JSON string, list or null)")


def parse_yaml(text):
    lines = [(i + 1, l) for i, l in enumerate(text.split("\n"))]
    lines = [(n, l) for n, l in lines if l.strip() and not l.lstrip().startswith("#")]
    pos = [0]

    def block(indent):
        node = {}
        while pos[0] < len(lines):
            lineno, line = lines[pos[0]]
            cur = len(line) - len(line.lstrip(" "))
            if "\t" in line[:cur + 1]:
                raise YamlError(f"line {lineno}: tabs are not allowed")
            if cur < indent:
                break
            if cur > indent:
                raise YamlError(f"line {lineno}: unexpected indentation")
            key, rest = _parse_key(line.strip(), lineno, allow_bare=indent > 0)
            if key in node:
                raise YamlError(f"line {lineno}: duplicate key {key!r}")
            pos[0] += 1
            value = _parse_scalar(rest, lineno)
            if value is _BLOCK:
                if pos[0] >= len(lines) or (len(lines[pos[0]][1]) - len(lines[pos[0]][1].lstrip(" "))) <= indent:
                    raise YamlError(f"line {lineno}: key {key!r} has no value")
                value = block(indent + 2)
            node[key] = value
        return node

    result = block(0)
    if pos[0] != len(lines):
        raise YamlError(f"line {lines[pos[0]][0]}: unexpected indentation")
    return result


# --------------------------------------------------------------------------------------------
# Import (merge) and validation
# --------------------------------------------------------------------------------------------


def import_language(catalog, lang, yaml_nodes):
    """Merge yaml_nodes into the catalog. Returns (changed_keys, unknown_keys)."""
    changed, unknown = [], []
    source_lang = catalog.source_language
    for key, node in yaml_nodes.items():
        if key not in catalog.strings:
            unknown.append(key)
            continue
        entry = catalog.entry(key)
        if node is None:
            continue
        locs = entry.get("localizations", {})
        existed = lang in locs
        template = locs.get(source_lang)
        if lang == source_lang and node == key and not existed:
            continue  # fallback value, nothing to store
        before = copy.deepcopy(entry)
        loc = locs.get(lang, {})
        if not existed:
            loc = {}
        apply_node(loc, node, template)
        if not loc:
            continue
        if not existed:
            keys = sorted(list(locs.keys()) + [lang])
            entry["localizations"] = {k: (loc if k == lang else locs[k]) for k in keys}
        else:
            entry["localizations"][lang] = loc
        if entry != before:
            changed.append(key)
    return changed, unknown


PLACEHOLDER = re.compile(
    r"%(?:(\d+)\$)?(?:#@([A-Za-z0-9_]+)@|%|[-+0#]*(?:\d+|\*)?(?:\.(?:\d+|\*))?(hh|h|ll|l|q|L|z|t|j)?([@dDiuUxXoOfeEgGcCsSpaAF])|(arg))"
)


def placeholders(text):
    """-> (positional {pos: type}, ordered [type], named [name], arg count)."""
    positional, ordered, named, args = {}, [], [], 0
    for m in PLACEHOLDER.finditer(text):
        pos, name, mod, conv, arg = m.groups()
        if m.group(0) == "%%":
            continue
        if name:
            named.append(name)
        elif arg:
            args += 1
        else:
            kind = (mod or "") + conv
            if pos:
                positional[int(pos)] = kind
            else:
                ordered.append(kind)
    return positional, tuple(sorted(ordered)), tuple(sorted(named)), args


PLURAL_REQUIRED = {
    "en": {"one", "other"}, "de": {"one", "other"}, "es": {"one", "other"}, "fr": {"one", "other"},
    "it": {"one", "other"}, "pt": {"one", "other"}, "nl": {"one", "other"}, "sv": {"one", "other"},
    "ja": {"other"}, "ko": {"other"}, "zh": {"other"}, "vi": {"other"}, "th": {"other"}, "id": {"other"},
    "ru": {"one", "few", "many", "other"}, "uk": {"one", "few", "many", "other"},
    "pl": {"one", "few", "many", "other"}, "ar": {"zero", "one", "two", "few", "many", "other"},
}


def required_plural(lang):
    base = lang.split("-")[0].lower()
    return PLURAL_REQUIRED.get(base, {"other"})


def _leaves(node, path=()):
    if isinstance(node, dict):
        for k, v in node.items():
            yield from _leaves(v, path + (k,))
    elif node is not None:
        yield path, node


def _plural_groups(node, path=()):
    if isinstance(node, dict):
        for k, v in node.items():
            if k == "plural" and isinstance(v, dict):
                yield path, v
            yield from _plural_groups(v, path + (k,))


def load_glossary(path):
    if not path or not Path(path).exists():
        return []
    terms = []
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            terms.append(line)
    return terms


def check_catalog(catalog, glossary=()):
    problems = []
    source_lang = catalog.source_language
    for key in catalog.keys():
        entry = catalog.entry(key)
        if not entry_is_exportable(entry):
            continue
        src_node = effective_source(catalog, key)
        src_leaves = dict(_leaves(src_node)) if not isinstance(src_node, str) else {(): src_node}
        for lang in catalog.languages():
            if lang == source_lang:
                continue
            loc = entry.get("localizations", {}).get(lang)
            node = loc_to_node(loc)
            if node is None:
                problems.append((key, lang, "missing translation"))
                continue
            leaves = dict(_leaves(node)) if not isinstance(node, str) else {(): node}
            for path, value in leaves.items():
                src_value = src_leaves.get(path)
                if src_value is None:
                    src_value = next(iter(src_leaves.values()), None) if len(src_leaves) == 1 else None
                if isinstance(value, list) or isinstance(src_value, list) or src_value is None:
                    continue
                if placeholders(value) != placeholders(src_value):
                    problems.append((key, lang, f"placeholder mismatch at {'/'.join(path) or 'value'}: {src_value!r} vs {value!r}"))
                for term in glossary:
                    # ASCII boundaries: in Chinese or Japanese the term sits right next to other letters.
                    pat = re.compile(rf"(?<![A-Za-z0-9_]){re.escape(term)}(?![A-Za-z0-9_])", re.IGNORECASE)
                    if pat.search(src_value) and not pat.search(value):
                        problems.append((key, lang, f"glossary term {term!r} not kept"))
            if isinstance(node, dict):
                need = required_plural(lang)
                for path, group in _plural_groups(node):
                    missing = need - set(group)
                    if missing:
                        problems.append((key, lang, f"plural categories missing: {sorted(missing)}"))
    return problems


# --------------------------------------------------------------------------------------------
# unused / prune
# --------------------------------------------------------------------------------------------

DYNAMIC_LITERAL = re.compile(r'"((?:[^"\\\n]|\\.)*\\\((?:[^"\\\n]|\\.)*)"')
INTERP = re.compile(r"\\\((?:[^()]|\([^()]*\))*\)")


def _swift_text(dirs):
    chunks = []
    for d in dirs:
        for p in sorted(Path(d).rglob("*.swift")):
            try:
                chunks.append(p.read_text(encoding="utf-8", errors="ignore"))
            except OSError:
                pass
    return "\n".join(chunks)


def unused_keys(catalog, source_dirs):
    """-> dict(unused=[...], uncertain=[...], used=[...]). Literal reference = key between quotes."""
    text = _swift_text(source_dirs)
    patterns = []
    for m in DYNAMIC_LITERAL.finditer(text):
        parts = INTERP.split(m.group(1))
        if any(parts):
            patterns.append(parts)
    result = {"unused": [], "uncertain": [], "used": []}
    for key in catalog.keys():
        quoted = json.dumps(key, ensure_ascii=False)
        escaped = '"' + key.replace("\\", "\\\\").replace('"', '\\"') + '"'
        if key and (quoted in text or escaped in text):
            result["used"].append(key)
            continue
        dynamic = False
        for parts in patterns:
            prefix, suffix = parts[0], parts[-1]
            if (prefix or suffix) and key.startswith(prefix) and key.endswith(suffix) and len(key) >= len(prefix) + len(suffix):
                dynamic = True
                break
        result["uncertain" if dynamic else "unused"].append(key)
    return result


def prune_keys(catalog, keys):
    for key in keys:
        catalog.strings.pop(key, None)


# --------------------------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------------------------


def _languages(catalog, selected):
    return selected or catalog.languages()


def cmd_export(args):
    catalog = load_catalog(args.catalog)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    for lang in _languages(catalog, args.lang):
        (out / f"{lang}.yaml").write_text(export_language(catalog, lang), encoding="utf-8")
    return 0


def _import_dir(catalog, src, langs):
    unknown_all = []
    for lang in _languages(catalog, langs):
        path = Path(src) / f"{lang}.yaml"
        if not path.exists():
            continue
        try:
            nodes = parse_yaml(path.read_text(encoding="utf-8"))
        except YamlError as e:
            print(f"{path.name}: {e}", file=sys.stderr)
            raise SystemExit(2)
        _, unknown = import_language(catalog, lang, nodes)
        unknown_all += [(k, lang, "key not in catalog") for k in unknown]
    return unknown_all


def _failing(problems):
    """Problems that stop a check or an import. A sentence may be rephrased without the product name, so a dropped
    glossary term is listed for review but does not fail."""
    return any(not msg.startswith("glossary term") for _, _, msg in problems)


def cmd_import(args):
    catalog = load_catalog(args.catalog)
    problems = _import_dir(catalog, args.src, args.lang)
    problems += check_catalog(catalog, load_glossary(args.glossary))
    for key, lang, msg in problems:
        print(f"{lang}\t{key}\t{msg}", file=sys.stderr)
    if _failing(problems):
        return 1
    save_catalog(catalog, args.catalog)
    return 0


def cmd_check(args):
    catalog = load_catalog(args.catalog)
    problems = []
    if args.src:
        problems += _import_dir(catalog, args.src, None)
        wanted = {k for k in catalog.keys() if entry_is_exportable(catalog.entry(k))}
        for lang in catalog.languages():
            path = Path(args.src) / f"{lang}.yaml"
            if path.exists():
                present = set(parse_yaml(path.read_text(encoding="utf-8")))
                problems += [(k, lang, "key missing from YAML") for k in sorted(wanted - present)]
    problems += check_catalog(catalog, load_glossary(args.glossary))
    for key, lang, msg in problems:
        print(f"{lang}\t{key}\t{msg}")
    return 1 if _failing(problems) else 0


def cmd_roundtrip(args):
    original = Path(args.catalog).read_bytes()
    with tempfile.TemporaryDirectory() as tmp:
        catalog = load_catalog(args.catalog)
        for lang in catalog.languages():
            (Path(tmp) / f"{lang}.yaml").write_text(export_language(catalog, lang), encoding="utf-8")
        for lang in catalog.languages():
            import_language(catalog, lang, parse_yaml((Path(tmp) / f"{lang}.yaml").read_text(encoding="utf-8")))
        copy_path = Path(tmp) / "out.xcstrings"
        save_catalog(catalog, copy_path)
        ok = copy_path.read_bytes() == original
        # Also prove the serializer reproduces the file when it does have to write it.
        fresh = load_catalog(args.catalog)
        fresh._text = None
        fresh._original = None
        reproduced = dumps_catalog(fresh).encode("utf-8") == original
    print(f"roundtrip identical: {ok}; serializer reproduces file: {reproduced}")
    return 0 if ok else 1


def cmd_unused(args):
    catalog = load_catalog(args.catalog)
    result = unused_keys(catalog, args.sources)
    if args.json:
        print(json.dumps(result, ensure_ascii=False, indent=2))
    else:
        for kind in ("unused", "uncertain"):
            for key in result[kind]:
                print(f"{kind}\t{key}")
        print(f"used={len(result['used'])} unused={len(result['unused'])} uncertain={len(result['uncertain'])}")
    return 0


def cmd_prune(args):
    catalog = load_catalog(args.catalog)
    keys = [l.rstrip("\n") for l in Path(args.keys_file).read_text(encoding="utf-8").splitlines() if l]
    prune_keys(catalog, keys)
    save_catalog(catalog, args.catalog)
    return 0


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = p.add_subparsers(dest="cmd", required=True)
    e = sub.add_parser("export"); e.add_argument("catalog"); e.add_argument("--out", required=True); e.add_argument("--lang", action="append")
    i = sub.add_parser("import"); i.add_argument("catalog"); i.add_argument("--from", dest="src", required=True); i.add_argument("--lang", action="append"); i.add_argument("--glossary")
    c = sub.add_parser("check"); c.add_argument("catalog"); c.add_argument("--from", dest="src"); c.add_argument("--glossary")
    r = sub.add_parser("roundtrip"); r.add_argument("catalog")
    u = sub.add_parser("unused"); u.add_argument("catalog"); u.add_argument("--sources", nargs="+", required=True); u.add_argument("--json", action="store_true")
    pr = sub.add_parser("prune"); pr.add_argument("catalog"); pr.add_argument("--keys-file", required=True)
    args = p.parse_args(argv)
    return {"export": cmd_export, "import": cmd_import, "check": cmd_check, "roundtrip": cmd_roundtrip,
            "unused": cmd_unused, "prune": cmd_prune}[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
