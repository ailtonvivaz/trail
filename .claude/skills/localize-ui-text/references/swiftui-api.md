# Which API carries text

## Contents
- The table
- Notes on the hard cases

## The table

| Situation | Use | Do not use |
| --- | --- | --- |
| Text directly in a view (`Text`, `Button`, `Label`, `Section`, `Toggle`, `.help`, `.navigationTitle`) | the key literal: `Text("logs.empty")` | `Text(LocalizedStringResource("…"))`, `Text(String(localized: "…"))` (resolves early and ignores `\.locale`) |
| Key with values | interpolation in the literal: `Text("logs.count \(shown) \(total)")` → key `logs.count %lld %lld` | concatenating with `+` (becomes a `String`, not localized) |
| Text carried by a property, enum, model, error, parameter or `@Observable` | `LocalizedStringResource` | `String`, `LocalizedStringKey` |
| Two localized texts in one sentence | `Text("source.footer \(Text(kind.title)) \(Text(kind.summary))")` | `String(localized:)` inside the interpolation |
| Ternary between two keys | `cond ? LocalizedStringResource("a.b") : "a.c"` (the first branch fixes the type) | `LocalizedStringKey(cond ? "a" : "b")` |
| Key built at runtime from a known set (for example a service id) | `LocalizedStringResource(String.LocalizationValue(stringLiteral: "services.feature.\(id)"))` | interpolating straight into a localized literal (it becomes `services.feature.%@`) |
| API that requires `String` (AppKit: `NSMenuItem`, `NSSavePanel`, `NSAlert`, `placeholderString`, `setAccessibilityLabel`; Charts series; text that becomes saved data) | `String(localized:)` | `NSLocalizedString`, `String(format:)` |
| SwiftUI inside an `NSHostingMenu` (a status item menu) | resolve the title: `Button(String(localized: "key"))` | `Button("key")` |
| Data: app names, URLs, logs, values typed by a person or read from a device | `Text(verbatim:)` or `Text(stringVariable)` | putting it in the catalog |
| Numbers, dates, durations, lists | `format:` / `.formatted()` | fixed formats (`String(format:)`, `DateFormatter.dateFormat`) |

## Notes on the hard cases

- **Capitalization goes in the text**, never in `.textCase` at runtime.
- **`Text` reads Markdown in a localized text:** `*.example.com … hml-*.example.com` loses its asterisks and turns
  italic. Escape them in the catalog (`\*`), only for a key that `Text` shows: `String(localized:)` keeps the backslash.
- **Runtime-built keys:** `unused` reports them as dead because no literal mentions them. Check each candidate
  before `prune`; keep a short comment where the key is built.
- **Menus hosted by `NSHostingMenu`:** the items are built in the development language even when the system
  language differs, so the title must already be resolved with `String(localized:)`.
- **`String(localized:)` inside a view** resolves at the time it runs and ignores the `\.locale` environment, so a
  view that is previewed or forced into another language shows the wrong one. Inside a view, pass the key literal.
- A property that only the view reads still carries a `LocalizedStringResource` when it is text: the type is what
  keeps it localizable on its way to the view.
