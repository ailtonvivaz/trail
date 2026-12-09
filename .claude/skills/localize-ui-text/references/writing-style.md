# Writing style

## Contents
- English
- Other languages
- Never in the UI text

## English

- Title Case for buttons, menu items, tabs, headers and short titles (macOS convention); sentence case for
  sentences and descriptions.
- Errors: "Couldn’t …", then what to do next when there is something to do. Typographic apostrophe (’).
- No em dash. "·" only between metadata items. Ellipsis (…) only for a command that needs more input.
- Empty state: the title says what is missing, the description says what to do and does not repeat the title.
- No "please", no "we", no filler, no text that narrates what a control does, no design notes on screen.
- Never a fixed device type ("iPhone", "tablet", "phone"): say "device" or interpolate the name from the device.
  A number that exists in code (a minimum version, a limit) is interpolated, never typed into the text.
- A platform or brand name quoted in a sentence has the same spelling and capitalization in every key that
  mentions it. Use the vendor's official spelling.
- Check new English against how the platform itself words the same thing (macOS and iOS settings, Android settings).

## Other languages

- `pt-BR`: capitalize like Apple's pt-BR. Short titles (buttons, menu items, tabs, column headers, section and
  window titles) take Title Case: every main word capitalized, the short connectives (de, da, do, das, dos, e, em,
  na, no, para, por, com, a, o, as, os, ao, à, um, uma) lowercase, as in "Todos os Apps", "Capturar Tela". Sentences
  (descriptions, footers, errors, help, anything ending in a period or longer than a short label) stay in sentence
  case, with official feature names in the vendor's spelling. "dispositivo" for device, "app" (not "aplicativo").
  Technical terms a developer sees in English in their tools stay in English with the value repeated (see the hard
  rules in SKILL.md).
- `zh-Hans`: read the existing `zh-Hans` values next to `en` and `pt-BR` to match terms and length; use the
  platform's own Simplified Chinese wording for platform features.
- New language: translate against `en`, use an existing language as the tone anchor, and keep "Trail" as written.
- Prefer the platform's own translation for a platform feature: how macOS, iOS or Android name it in that language.

## Never in the UI text

- "Trail" is never translated; feature names (captures, recordings, scenarios) are.
- Internal names: runtime, daemon, provider and capability are implementation words. Use "Trail" or the plain
  word the person already knows.
- Data from the device or the app under test: show it verbatim.
