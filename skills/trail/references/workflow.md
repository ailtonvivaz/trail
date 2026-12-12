# Working on one device

Use the ID from `list_devices` for a script. A short reference, exact name or platform must resolve unambiguously.
`start_device` changes device state. Check `get_device_control` on a conflict. Let the other controller finish unless the user explicitly approves interrupting it.

## Check the app before each transition

`list_apps` identifies installed apps. `select_app` chooses a default where supported. A selection does not prove focus.
Use `get_app` with operation `context`. Launch only if required. Relaunch interrupts the process and preserves app data.
These examples assume one started device and a test app with a Details button.

```sh
trail devices list
trail app context
trail app launch com.example.app
trail snapshot --app com.example.app
```

Inspect the snapshot before acting. Compact `lines` carry roles, text, identifiers and flags. A system window may own the foreground. Wait through `loading`, `blank` or `transitioning` for a landmark you recognize. Use `format` set to `full` for frames and `stableId` to compare reads. Never target a stableId.

## Choose the target

Serialize actions and their observations on this device. An intervening read can reassign every `eN`.
Only if the latest snapshot still identifies the intended Details button as `e12`, choose one surface for the tap.

```sh
trail tap @e12 --app com.example.app --completion change
```

In MCP `tap`, `application` targets the action. Omitting it targets the foreground app. `completion.applicationId` scopes the observation after input. Check focus before acting.

```json
{"application":{"kind":"identifier","identifier":"com.example.app"},"query":{"elementId":"e12"},"completion":{"mode":"change","applicationId":"com.example.app"}}
```

For a repeatable query use `accessibilityIdentifier` or exact `value`, narrowed by `label` or `role`. Verify row identity before using a zero-based `index`. Use a normalized `point` in 0…1 only for a visible, verified target that the tree cannot name. Never use it to bypass a disabled control or protection.

- `fill` replaces the field. Check `fill.outcome` for `matched`, `transformed` or `unverifiable`. Verify the final formatted value with synthetic data. `type_text` appends. Confirm focus first.
- `scroll` with `until` and a stable query finds an item on this screen. Use `within` for a nested list and the correct axis for a carousel. A page scroll cannot navigate to another tab. Avoid repeated blind swipes.
- `completion` mode `change` waits for a change. Mode `settled` waits for quiet. Read `changed`, `terminal` and any returned `screen` together. A tap may only close the keyboard. Check the intended next state before moving on.
- After a deep link, recheck the app in front even if the action reported `application_not_foreground`. Stop if it is outside scope.
