# Turn a verified path into a Scenario

Check the installed schema and observe the flow first. Write the smallest repeatable path that proves the requested result. Describe preconditions such as a seeded list and an app that starts on Search.

Set `timeout` beside the tool to allow more time for a slow response. A Scenario step accepts `1ms` to `300s` (5 minutes) and defaults to `10s`. For example, `timeout: 90s` lets a wait finish as soon as its condition holds. A number without a unit means milliseconds. Batch steps and individual calls allow up to `60s`. A wait or assertion with its own `timeoutMilliseconds` uses that value instead of the step timeout.

If the daemon reports a maximum of `60s` for a Scenario step, update the daemon. Check the active limit with `trail scenario schema`.

## Run against a local app instance

Open a trusted iOS Simulator build or Android APK with `trail instance open --build <path> --json` or `open_instance` (the `device` toolset). If the reply is lost, check `trail instance list` before trying again. Use the returned `deviceId` explicitly with `--device` or MCP. The app is already running. An Android app reaches the internet and real servers through the Mac: pass `--offline on` or `offline: true` when the test must not. It can't read your home folder or another instance's data, but it can read the Mac's temporary folders and external drives, so open only builds you trust. An iOS app is always offline, and asking for a connected one is refused. Check its operations with `trail instance show --device <id>`. Use a snapshot to choose an element, tap it and assert the next state. System actions such as restarting a device require a full device.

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

## Push notifications

Use `title`, `body` and string `data` on both platforms. For a complete message, supply only
`payload` alongside the optional app identifier. The Scenario takes the object itself.

```yaml
name: Receive an order update
app: com.example.app
platform: ios
steps:
  - go_home
  - send_push:
      payload:
        aps:
          alert: { title: "Order 42 ready", body: "Collect your order" }
          mutable-content: 1
        order: { id: 42, items: ["notebook"] }
```

On Android the equivalent object is `{notification: {title: "Order 42 ready", body: "Collect your order"}, data: {order: "42"}}`.

On the iOS Simulator, allow notifications in the app, then use `go_home` and `send_push` as in the
example above. The receipt confirms that the simulator accepted the push. To open the alert, skip
`open_notifications` and target the banner button in `com.apple.springboard` while it is visible.
Use a unique title and verify the destination in the app after the tap. For a data-only push, Trail
requests a background update. The simulator may reject it. Physical iPhones and iPads require APNs.

### Android

Use a debuggable test app with Firebase Cloud Messaging. Send a message with `send_push` while the app
is in the background. The package defaults to the Scenario's app. A data-only message exercises the app's
handler. For an alert, allow notifications in the app first and give the message a title or body.
Use a unique title so a step can identify the alert without touching another app's notifications.

```yaml
name: Open an order notification
app: com.example.app
platform: android
steps:
  - go_home
  - send_push: { title: "Order 42 ready", body: "Collect your order", data: { order: "42" } }
  - open_notifications
  - wait_for_element: { applicationId: com.android.systemui, query: "Order 42 ready", until: appears }
  - tap: { application: { kind: identifier, identifier: com.android.systemui }, query: "Order 42 ready" }
```
