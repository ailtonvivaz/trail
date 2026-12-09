# The catalog tool: scripts/xcstrings.py

## Contents
- Commands
- Variations and plurals
- Removing dead keys
- Tests of the tool

`scripts/xcstrings.py` exports a String Catalog to YAML, merges translated values back, and validates. It writes the
file back in the style it read it, so an unchanged catalog is byte-identical and a diff contains only real changes.

## Commands

```sh
CAT=Apps/TrailDesktop/Resources/Localizable.xcstrings

python3 scripts/xcstrings.py export    $CAT --out <scratch> [--lang <code>]
python3 scripts/xcstrings.py check     $CAT [--from <scratch>]
python3 scripts/xcstrings.py import    $CAT --from <scratch> --lang <code>
python3 scripts/xcstrings.py roundtrip $CAT
```

- `export` writes one `<lang>.yaml` per language. `#` lines are context for the translator; `null` means missing.
  Edit only the values of the language you are translating, never keys, structure or other languages.
- `check --from <dir>` validates a YAML before importing it.
- `import` touches only the leaves whose value changed and marks them `translated`.
- `roundtrip` exports and imports and exits 0 only if the result is byte-identical.
- Keep the scratch directory outside the repository.

## Variations and plurals

Plural, device and width variations appear in the YAML as nested nodes (dimension, then selector, then text).
Translate every leaf of a variation, using the plural categories the target language needs (`zh-Hans`: `other`).
A width variation has no `other` fallback.

## Removing dead keys

```sh
python3 scripts/xcstrings.py unused $CAT --sources Sources Apps/TrailDesktop/Sources --json
# review the list: keys built at runtime can look unused
python3 scripts/xcstrings.py prune $CAT --keys-file keys.txt
```

`prune` removes exactly the keys listed in the file. Do not prune keys that are assembled dynamically.

## Tests of the tool

`python3 scripts/test_xcstrings.py` runs the tool's own tests. Run it when you change `xcstrings.py`.
