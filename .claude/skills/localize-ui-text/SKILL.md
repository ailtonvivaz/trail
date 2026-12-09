---
name: localize-ui-text
description: Writes, translates and reviews the user-visible text of the Trail Desktop and Trail Remote apps. Covers String Catalogs edited only through scripts/xcstrings.py (export to YAML, translate, review, import, check), semantic keys, which SwiftUI/AppKit API carries text, technical terms kept in English, "Trail" never translated, plurals and the copy style. Use when adding, changing, removing or translating any text a person sees in the apps (labels, buttons, menus, help tags, accessibility labels, empty states, errors, alerts), when adding a language, or when typing a property that carries text.
---

# Localize UI text

Catalogs: `Apps/TrailDesktop/Resources/Localizable.xcstrings` (+ `InfoPlist.xcstrings`) and
`Apps/TrailRemote/Resources/Localizable.xcstrings`. Languages: `en` (source), `pt-BR`, `zh-Hans`.
`Apps/TrailDesktop/Tests/LocalizationTests.swift` fails when a key is missing in any language, and CI runs
`python3 scripts/xcstrings.py check` on every catalog. The CLI and the MCP server are out of scope: their text is
English only and never localized.

## Hard rules

1. **No visible text in code.** Every string a person reads comes from the catalog, in every language.
2. **Never read or edit an `.xcstrings` by hand.** Always `scripts/xcstrings.py` and the YAML it exports
   ([references/catalog-tool.md](references/catalog-tool.md)). Hand edits produce huge diffs and break formatting.
3. **English first.** Write `en`, then translate. Never write another language and translate back.
4. **Semantic keys** (`logs.empty`, `network.flow.pending`), `extractionState: manual`. The text lives in the
   catalog, never in the key.
5. **A new key gets every language in the same change; an unused key is removed** (`unused`, then `prune`).
6. **Technical terms stay in English, with the value repeated** in each language (`pt-BR` "Debug" for `en`
   "Debug"). **Never `shouldTranslate: false`**: with semantic keys the build drops the key from every non-source
   table and the screen shows the raw key.
7. **Never translate data**: code identifiers, file names, CLI commands, names of recordings or scenarios, and
   anything from the app under test or the device (app names, URLs, logs, accessibility values) → `Text(verbatim:)`.
   Keyboard shortcut symbols depend on the platform, not the language: never in the catalog.
8. **"Trail" is never translated**, inside sentences too. Feature names (captures, recordings, scenarios…) are
   ordinary words and are translated. A translation may rephrase a sentence without the name ("Trail couldn't…" →
   "Não foi possível…").
9. **`check` and `roundtrip` green** for every catalog you touched before committing.

## Which API carries text (summary)

| Situation | Use |
| --- | --- |
| Text directly in a view (`Text`, `Button`, `Label`, `Toggle`, `.help`, `.navigationTitle`) | the key literal: `Text("logs.empty")` |
| Key with values | interpolation in the literal: `Text("logs.count \(shown) \(total)")` |
| Text carried by a property, enum, model, error or parameter | `LocalizedStringResource` (never `String`, never `LocalizedStringKey`) |
| AppKit or Charts API that requires `String`, text saved as data | `String(localized:)` |
| Data from the device, the app under test or the person | `Text(verbatim:)` |
| Numbers, dates, durations, lists | `format:` / `.formatted()` |

Hard cases (ternaries between keys, keys built at runtime, two localized texts in one sentence, SwiftUI inside an
AppKit menu): [references/swiftui-api.md](references/swiftui-api.md).

## Text that comes from the daemon

A new error `reason` emitted by the daemon gets an `error.*` key in the app's error presentation
(`PresentationError.reasonKey`), written after reading where the daemon emits it. A daemon `message` or `note` is
diagnostic, not UI copy: map its code to a key; show the raw message only for an unknown code.

## Writing the English

Short, plain, macOS conventions: Title Case for buttons, menu items, tabs and short titles; sentence case for
sentences. "Couldn’t …" for errors, with what to do next when there is something to do. Typographic apostrophe.
Empty state: the title says what is missing, the description says what to do. No filler, no "please", no "we".
Never hardcode a device type ("iPhone") or a number that exists in code: say "device" or interpolate.
Full style and per-language notes: [references/writing-style.md](references/writing-style.md).

## Translating

1. `python3 scripts/xcstrings.py export <catalog> --out <scratch> [--lang <code>]` (scratch outside the repo).
2. Fill the target language in its YAML. Read the existing `pt-BR` next to `en` to match tone, length and terms.
   Use Apple's own wording where Apple has the same string or term: on a Mac, get the evidence with this
   skill's `scripts/lochness` (`suggest`, `lookup`; [references/apple-wording.md](references/apple-wording.md)).
3. **Review pass**, `en` next to the target: meaning matches; placeholders (`%@`, `%lld`, `%1$@`) intact and in a
   valid order; "Trail" and technical terms kept; short strings stay short; punctuation of the target language.
4. `python3 scripts/xcstrings.py import <catalog> --from <scratch> --lang <code>`
5. `python3 scripts/xcstrings.py check <catalog>` and
   `python3 scripts/xcstrings.py roundtrip <catalog>`. Red (a missing translation, a placeholder) → fix the YAML,
   import again.
6. On a Mac, `lochness check <catalog> -p macOS` (Desktop) or `-p iOS` (Remote) for the keys you touched
   (`lochness` = `scripts/lochness/lochness-cli` in this skill's folder): system vocabulary that differs from
   Apple's is fixed, other differences are explained in the PR.

Plurals use a `plural` variation (or `substitutions` for several values), never "1 points"; each language uses the
categories it needs (`zh-Hans`: only `other`).

## Before you commit

```
- [ ] Read the view where each new or changed key appears
- [ ] en written first; every language filled; no unused key left
- [ ] No shouldTranslate: false; data shown with Text(verbatim:)
- [ ] check + roundtrip green for each touched catalog
- [ ] The catalog diff contains only the keys you meant to change
```

## Verify

```sh
python3 scripts/xcstrings.py check Apps/TrailDesktop/Resources/Localizable.xcstrings
python3 scripts/xcstrings.py roundtrip Apps/TrailDesktop/Resources/Localizable.xcstrings
python3 scripts/xcstrings.py check Apps/TrailRemote/Resources/Localizable.xcstrings
python3 scripts/test_xcstrings.py   # only when you changed the tool itself
```

## Related skills

- `fix-bug`: when a bug fix changes visible text.
- `write-tests`: tests for presentation code that carries text.
