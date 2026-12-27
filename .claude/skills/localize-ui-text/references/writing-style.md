# Writing style

## Contents
- English
- Other languages
- Never in the UI text

## English

- Title Case for buttons, menu items, tabs, headers, picker options, the labels of rows and fields ("Packet Loss") and
  short titles (macOS convention); sentence case for sentences, descriptions, help and search placeholders.
- Errors: "Couldn’t …", then what to do next when there is something to do. Typographic apostrophe (’).
- No em dash. "·" only between metadata items. Ellipsis (…) only for a command that needs more input.
- Empty state: the title says what is missing, the description says what to do and does not repeat the title.
- No "please", no "we", no filler, no text that narrates what a control does, no design notes on screen.
- Never a fixed device type ("iPhone", "tablet", "phone"): say "device" or interpolate the name from the device.
  A number that exists in code (a minimum version, a limit) is interpolated, never typed into the text.
- "computer" for the machine that runs Trail when it may be a Mac, Linux or Windows; "Mac" only for what exists only on
  a Mac. The program there is "Trail"; "Trail Desktop" only when the step happens in its window. On the iPhone and iPad
  the app calls itself "Trail", its name on the Home Screen; "Trail Mobile" only tells it apart from Trail Desktop.
- A platform or brand name quoted in a sentence has the same spelling and capitalization in every key that
  mentions it. Use the vendor's official spelling.
- Check new English against how the platform itself words the same thing (macOS and iOS settings, Android settings).

## Other languages

- `pt-BR`: capitalize like Apple's pt-BR, which is not sentence case everywhere.
  - A short label (button, menu item, tab, column header, the label of a row or field, section, window or empty-state
    title, picker option) takes
    Title Case: every main word capitalized, the small words (a, o, as, os, à, ao, e, ou, de, da, do, em, na, no, por,
    para, pelo, pela, com, sem, até, como, via, um, uma) lowercase. "Todos os Apps", "Capturar Tela", "Não Permitido",
    "Reproduzir Neste Mac", "Instalar sem Reiniciar".
  - A label that is a sentence stays in sentence case, even when its English is in Title Case: an error ("Não foi
    possível abrir o app"), an order to the person ("Selecione um app"), a question ("Apagar este dispositivo?"), a
    statement ("A seleção do app mudou"). So do descriptions, footers and help.
  - A sentence that quotes a label repeats its capitals: "Ative Interceptar Tráfego para ver as requests do app."
  - "dispositivo" for device, "app" (not "aplicativo"), official feature names in the vendor's spelling. Technical
    terms a developer sees in English in their tools stay in English with the value repeated (see the hard rules in
    SKILL.md).
- `zh-Hans`: read the existing `zh-Hans` values next to `en` and `pt-BR` to match terms and length; use the
  platform's own Simplified Chinese wording for platform features.
- New language: translate against `en`, use an existing language as the tone anchor, and keep "Trail" as written.
- Prefer the platform's own translation for a platform feature: how macOS, iOS or Android name it in that language.

## Never in the UI text

- "Trail" is never translated; feature names (captures, recordings, scenarios) are.
- Internal names: runtime, daemon, provider and capability are implementation words. Use "Trail" or the plain
  word the person already knows.
- Data from the device or the app under test: show it verbatim.
