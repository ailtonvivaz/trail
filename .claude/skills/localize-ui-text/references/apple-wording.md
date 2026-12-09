# Apple's wording (lochness)

People read Apple's words for the same things all day: "Cancel", "Not Now", "Turn On", "Screen Recording",
"Lock Screen". An app that uses the same words reads like part of the system; one that invents its own reads like a
port, even when its translation is correct. The skill's `scripts/lochness` looks up how Apple translated a
string, or the UI phrases inside it, in macOS and the iOS simulator runtime installed on this Mac. Use it as
evidence while translating and reviewing. It runs only on a Mac; without it, follow the rest of the skill.

Below, `lochness` is `.claude/skills/localize-ui-text/scripts/lochness/lochness-cli`
(from the repository root). Platform: `-p macOS` for Trail Desktop, `-p iOS` for Trail Remote. Languages: the
catalog's own (`-l pt-BR,zh-Hans` today; leave `-l` out to use the catalog's).

## 1. The database

`lochness status` first.

- **None yet:** say you are building a local database of Apple's translations from this Mac (nothing is
  downloaded; `lochness purge` removes it), then build only what Trail needs, in the background:
  `lochness scan --only macOS --only iOS --langs pt-BR,zh-Hans` (about a minute, well under 1 GB; every language
  is 4–5 GB and ten minutes). A new language later means `purge` and a new scan with the larger set.
- **No iOS runtime found:** iOS wording is missing; say so (Xcode › Settings › Components installs one).
- **"not scanned yet":** macOS or a runtime was updated; `lochness scan` adds just that. The old data still works.
- Never `--force` a scan that stopped for disk space, and `purge` only when asked.

## 2. Evidence for the strings

```sh
lochness suggest Apps/TrailDesktop/Resources/Localizable.xcstrings -p macOS --only-missing -o <scratch>/suggest.json
echo "Start Recording" | lochness suggest - -p macOS -l pt-BR,zh-Hans     # strings not in the catalog yet
lochness lookup "Not Now" -l pt-BR,zh-Hans -p macOS                        # one string
lochness search "recording"                                                # Apple's English with these words
```

Each string comes back with `match`:

- `exact`: Apple ships this English string. `translations.<lang>` has Apple's majority translation (`apple`), its
  `agreement`, `examples` (which bundles), `alternatives` when Apple is split, and `ours`/`matches_apple` when the
  catalog already has one.
- `terms`: no exact match, but Apple UI phrases inside the string, with their translations. A `phrase` (two or more
  words) is strong evidence; a single `word` is a hint only (Apple may use it in another sense).
- `none`: nothing to go on; write it in Apple's style.

Write `suggest` output to a scratch file outside the repository and read it in parts.

## 3. Translate with it

1. **Exact match, clear agreement: use Apple's translation as is**, punctuation and typographic characters
   included. That is the system vocabulary: Cancel, Done, Delete, Not Now, Continue, Settings, Allow, Turn On…
2. **Check the context first.** Apple's string may come from another feature (a *video* recording is not an
   *audio* one). Read `examples` and `alternatives` and pick what fits Trail's meaning.
3. **Apple split:** take the majority, unless a minority comes from bundles closer to Trail's context.
4. **An English value in a non-English language is a leftover**, not a choice, unless it is a name (Wi-Fi,
   Bluetooth).
5. **`terms`: use the phrases as a glossary** for the whole string, adapted to the sentence's grammar, and keep each
   term the same across the catalog.
6. **Apple feature and product names take Apple's translation** (Screen Time, Lock Screen, Control Center, Focus,
   Live Activities…). Look up any you are unsure of.
7. **Trail's own rules still win:** "Trail" is never translated, technical terms stay in English, keys and English
   values never change (SKILL.md).

## 4. Review

```sh
lochness check Apps/TrailDesktop/Resources/Localizable.xcstrings -p macOS
lochness check Apps/TrailRemote/Resources/Localizable.xcstrings -p iOS
```

`check` lists strings whose English matches Apple's exactly but whose translation differs, and the ones missing
where Apple has one. Fix system vocabulary. Keep a difference when the context says Apple's string means
something else, and say in the pull request which ones you kept and why. Report how many strings matched Apple,
how many used Apple's terms, and which had no evidence (those deserve a native speaker's look).

The database is Apple's text from this Mac: use it as reference, never copy dumps of it into the repository.
