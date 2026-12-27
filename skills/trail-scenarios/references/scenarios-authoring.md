# Turn a verified path into a Scenario

Check the installed schema and observe the flow first. Write the smallest repeatable path that proves the requested result. Describe preconditions such as a seeded list and an app that starts on Search.

## Run against a local app instance

Open a trusted iOS Simulator build or Android APK with `trail instance open --build <path> --json` or `open_instance` (the `device` toolset). If the reply is lost, check `trail instance list` before trying again. Use the returned `deviceId` explicitly with `--device` or MCP. The app is already running. Check its operations with `trail instance show --device <id>`. Use a snapshot to choose an element, tap it and assert the next state. System actions such as restarting a device require a full device.

Read the Run before cleanup. With the user's approval, call `trail instance discard --device <id> --confirm` or `discard_instance` with `confirm: true`. Discard stops the app and deletes its temporary data. Saved Runs remain readable by ID.

## Choose a query

- Read the current automation snapshot. Always use the element’s `accessibilityIdentifier` when it has one, with a `role` when useful: text changes with the language and the copy. Only without an identifier use `label` or text (`query: Save`) for a unique target, and tell the user which elements lack one. Recheck the entity before relying on a zero-based `index`. Never write an `@eN` reference: it names an element of one screen read.
- The accessibility tree has additional roles, including `checkbox` and `cell`. Only the role from the automation vocabulary belongs in a query. `heading` is a trait.
- A step's `title`, beside the tool, names it in the Run and the evidence. Declare synthetic inputs under `vars` and use them as `${NAME}`. A variable without a default needs a value at run time (`--env NAME=value`). Mark passwords `{ secret: true }`; Trail keeps their values out of its own text. Keep secrets out of files, command history and reports.

## Search inside a list

The example app shows a result list after the search button is pressed. Its row identifiers are stable across refreshes.

```yaml
name: Find a saved item
app: com.example.app
vars:
  QUERY: Blue
steps:
  - launch_app
  - fill: { query: { accessibilityIdentifier: searchField }, text: "${QUERY}" }
  - tap: { query: { accessibilityIdentifier: searchButton, role: button } }
    title: Show matching items
  - wait_for_element: { query: { accessibilityIdentifier: results }, until: appears }
    timeout: 5s
  - scroll: { until: { query: { accessibilityIdentifier: item42 } }, within: { accessibilityIdentifier: results }, direction: down, maxSwipes: 4 }
  - tap: { query: { accessibilityIdentifier: item42 } }
  - assert_element: { query: { accessibilityIdentifier: detailTitle }, until: hasText, text: "Blue notebook" }
```

Use `fill` to set a field's whole value: it clears the field first. `type_text` types at the caret and appends; without `query` it types into the field that has focus, such as `- type_text: { text: " notebook" }` right after the `fill` above. Neither checks the result: an input mask may format the text and a field may filter it, so check the value with `assert_element`. Keep `scroll` bounded and scoped to the right container. Its `until` target does not accept `disappears`.

Verify the final entity, not just a navigation change. For negative tests, require the specific error and a positive landmark. `until: disappears` alone cannot prove deletion.

A step that names no `applicationId` acts on the Scenario's `app`. The schema has no screen reader commands or speech assertions. For a spoken error, author the functional check here and run a separate reader journey. `assert_element` does not prove speech.
