# Working on one device

Use the ID from `list_devices` for a script. A short reference, exact name or platform must resolve unambiguously.
Set `TRAIL_DEVICE` to the canonical ID. The daemon remembers the resolved device per client and default selector until it restarts. A launcher can pass a distinct `TRAIL_SESSION_ID` per task across CLI processes. Each MCP server has its own identity. An explicit `--device` or `deviceId` applies to one call.
`start_device` changes device state. Check `get_device_control` on a conflict. Let the other controller finish unless the user explicitly approves interrupting it.

## Check the app before each transition

`list_apps` identifies installed apps. `select_app` chooses without opening. Launch and activate select on success for this client and device. A selection does not prove focus. After a daemon restart, select the app again.
Use `get_app` with operation `context`. Launch only if required. Relaunch interrupts the process and preserves app data.
These examples assume one started device and a test app with a Details button.

```sh
trail devices list
trail app context
trail app launch com.example.app
trail snapshot
```

Inspect the snapshot before acting. Compact `lines` carry roles, text, identifiers and flags. A system window may own the foreground. Wait through `loading`, `blank` or `transitioning` for a landmark you recognize. Use `format` set to `full` for frames and `stableId` to compare reads. Never target a stableId.

## Choose the target

Serialize actions and their observations on this device. An intervening read can reassign every `eN`. Never carry references across clients, devices, apps or sessions.
Only if the latest snapshot still identifies the intended Details button as `e12`, choose one surface for the tap.

```sh
trail tap @e12 --completion change
```

Without an app, a snapshot follows focus. Element actions, scrolling and waits require the selected app in focus, or use the focused app when none is selected. After a switch, check context and take another snapshot. To target a different app for one tap, use `--app` or set `application` in MCP. If you supply `completion.applicationId` for an element, name the same app. For physical input with semantic completion, include `applicationId` in `completion`.

```json
{"query":{"elementId":"e12"},"completion":{"mode":"change"}}
```

For a repeatable query use `accessibilityIdentifier` or exact `value`, narrowed by `label` or `role`. Verify row identity before using a zero-based `index`. Use a normalized `point` in 0…1 only for a visible, verified target that the tree cannot name. Never use it to bypass a disabled control or protection.

- `fill` replaces the field. Check `fill.outcome` for `matched`, `transformed` or `unverifiable`. Verify the final formatted value with synthetic data. `type_text` appends. Confirm focus first.
- `scroll` with `until` and a stable query finds an item on this screen. Use `within` for a nested list and the correct axis for a carousel. A page scroll cannot navigate to another tab. Avoid repeated blind swipes.
- `completion` mode `change` waits for a change. Mode `settled` waits for quiet. Read `changed`, `terminal` and any returned `screen` together. A tap may only close the keyboard. Check the intended next state before moving on.
- After a deep link, recheck the app in front even if the action reported `application_not_foreground`. Stop if it is outside scope.
