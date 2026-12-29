# Working on one device

Use the ID from `list_devices` for a script. A short reference, exact name or platform must resolve unambiguously.
Set `TRAIL_DEVICE` to the canonical ID. The daemon remembers the resolved device per client and default selector until it restarts. A launcher can pass a distinct `TRAIL_SESSION_ID` per task across CLI processes. Each MCP server has its own identity. An explicit `--device` or `deviceId` applies to one call.
Without a default, Trail selects the only device in use. Running simulators and emulators count. To keep a physical device in use, run `trail devices use <device>` or call `use_device`. For one call to an idle phone, pass `--device` or `deviceId`.
`start_device` changes device state. Check `get_device_control` on a conflict. Let the other controller finish unless the user explicitly approves interrupting it.

Devices an Appium server provides (`list_appium_devices`, `trail appium device list`) start only when named, never by platform. `start_device` opens a session the server may charge for: stop it when done. It ends by itself after its idle limit. Save one with `save_appium_device`; a person adds the server and its key with `trail appium server add <name> --url <url>`. Saved apps, files and most device tools are not offered there (`list_capabilities`).

## Check the app before each transition

`list_apps` identifies installed apps. `select_app` chooses without opening. Launch and activate select on success for this client and device. A selection does not prove focus. After a daemon restart, select the app again.
Use `get_app` with operation `context`. Launch only if required. Relaunch interrupts the process and preserves app data.
These examples assume one device in use and a test app with a Details button.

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
{"query":"@e12","completion":{"mode":"change"}}
```

A text `query` is `@e12` from the latest snapshot or the element's exact text, as in the CLI; the object form names `value`, `label`, `accessibilityIdentifier`, `role` and `index`.

For a repeatable query use `accessibilityIdentifier` or exact `value`, narrowed by `label` or `role`. Verify row identity before using a zero-based `index`. Use a normalized `point` in 0…1 only for a visible, verified target that the tree cannot name. Never use it to bypass a disabled control or protection.

- `fill` clears the field, then enters the text. `type_text` appends at the caret; without `query` it types into the field that has focus. Neither checks the result: an input mask may format the text and a field may filter it. With `completion` `change` or `settled` the result also shows `field.value`, the field as that read saw it. Check the value with `assert_element`, using synthetic data.
- `scroll` with `until` and a stable query finds an item on this screen. Use `within` for a nested list and the correct axis for a carousel. A page scroll cannot navigate to another tab. Avoid repeated blind swipes.
- `completion` mode `change` waits for a change. Mode `settled` waits for quiet. Read `changed`, `terminal` and any returned `screen` together. A tap may only close the keyboard. Check the intended next state before moving on.
- After a deep link, recheck the app in front even if the action reported `application_not_foreground`. Stop if it is outside scope.

## Batches

When you already know the next steps, send them in one call: `run_batch` with up to 20 steps, or `trail batch run steps.json`. A step is one tool with its own arguments, plus optional `title` and `timeout`:

```json
{"steps":[{"fill":{"query":"@e3","text":"Ada"}},{"fill":{"query":"@e4","text":"${PASSWORD}"}},{"tap":{"query":"Save"},"timeout":"5s"}]}
```

Each step runs through its own tool, waits for its target to be actionable and for the screen to settle, and the batch stops at the first failure. The answer has a line per step and the screen after the last; `get_batch` reads each step's full answer. A step marked `effectUncertain` may have reached the device: read the screen before trying again. Act step by step when the next step depends on what you see.

`${NAME}` is filled from `TRAIL_VAR_NAME` in the environment of `trail mcp` or `trail` (and `--env` on the CLI), only in `text` and `query` and never in a batch that opens a URL. Trail never repeats its value, but a field that is not a password field shows it on the screen. Check an outcome with `assert_element`, which answers `passed: true` or `false`.
