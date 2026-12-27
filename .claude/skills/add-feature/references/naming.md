# Names of MCP tools, CLI commands and flags

These names are the contract agents, scripts and the agent skill depend on. Apply the rules; when they still allow
more than one reading, ask the maintainers in the proposal issue before you create the name.

## Principles

- **CLI = MCP = UI.** Every MCP tool has a matching CLI command, and both exist for anything the UI reads or
  changes. The surfaces only consume the core; never split a decision between the MCP and the CLI.
- **No `trail_` prefix** on tools: clients already show them as `mcp__trail__<name>`.
- **Reuse the name the domain already has** before inventing another. No new abbreviations.
- **Short responses.** No tool or command has a `detail` switch. A short answer is a type in
  `Sources/Client/TrailClient/Models/Brief/`; a new loop tool comes with its brief type. An error carries the next
  step (`TrailClientErrorGuidance` in `Sources/Client/TrailClient/Models/`).
- **Renames** need agreement in the proposal issue. Do not add an alias for an old name on your own.

## MCP tool names

`snake_case`, English, verb first, object after.

**The loop (frequent actions on the screen): one tool per verb, and the name is the gesture.** `snapshot`, `tap`,
`double_tap`, `long_press`, `swipe`, `drag`, `pinch`, `type_text`, `fill`, `clear_text`, `press_key`,
`press_button`, `go_home`, `go_back`, `open_app_switcher`, `shake`, `scroll`, `wait_for_screen_change`,
`wait_for_settled`, `wait_for_element`, `take_screenshot`. The target (`point` or `query`) is an argument, not a
tool. One verb is one gesture: no two names for the same gesture, no verb that collides with a device state.

**Outside the loop: `get_X` / `set_X` (or an own verb) per object.** The object is the thing read and written, not
each variant of it. Variants of the same object **and** the same risk share one tool with an `operation` argument;
otherwise they are separate tools. Examples in the catalog:

- `get_screen_reader` / `set_screen_reader`; acting through the reader is `perform_screen_reader_action`.
- `get_location` / `set_location`, `save_location_place`, `delete_location_place`, `control_location_trip`.
- `get_network_condition` / `set_network_condition`.
- A collection with items: `list_apps` + `get_app`; `list_captures` + `get_capture`.

**Verb patterns.** Read: `get_X` (one state), `list_X` (a collection), `probe_X`, `sample_X`. Write a value:
`set_X`. An action with an effect has its own verb: `start_device`, `install_app`, `launch_app`, `export_logs`,
`capture_screen`, `transfer_capture`. `_info` and `_status` are not suffixes by rule, only when that is the data's
name (`get_daemon_status`).

**A destructive or interrupting action is always a tool of its own.** No tool mixes a read with a write, or an
ordinary write with something that deletes saved data or interrupts another client: `erase_app`,
`delete_capture`, `forget_device`, `delete_device`, `release_device`, `take_over_device`, `reset_permissions`,
`delete_deep_link`, `restore_simulator_services`. See [agent-surface.md](agent-surface.md) for the lists to update.

**Capture and wait.** `snapshot` is the structured read of the screen (the tree). `take_screenshot` is an image to
look at. `capture_screen` saves an image or video into the gallery. Two waits outside the action itself:
`wait_for_screen_change` (the screen changed) and `wait_for_state_change` (a daemon topic changed). The wait after
an action comes in that action's response; do not add a parallel wait tool.

**Parameters.** `camelCase`. The device is always `deviceId` (optional; ID, short reference, exact name or
platform; falls back to `TRAIL_DEVICE` or automatic selection), declared once in
`device_id_schema` (`rust/crates/trail-mcp/src/support.rs`).
Other recurring names: `applicationId`, `sessionId`, `operation`, `point` (normalized 0...1), `query`, `confirm`.
Enum values reuse the ones already used in the same domain. `confirm: true` only on a tool that asks the person's
yes. Input schema at most 5 KiB per tool.

## `trail` CLI names

- **The loop at the first level, short, kebab-case:** `trail snapshot`, `tap`, `double-tap`, `long-press`, `swipe`,
  `drag`, `pinch`, `type`, `fill`, `clear-text`, `press-key`, `press-button`, `home`, `back`, `app-switcher`,
  `shake`, `scroll`. The CLI may be shorter than the tool (`type` ↔ `type_text`, `home` ↔ `go_home`); the map in
  `CLI_COMMANDS` makes the pairing official.
- **Everything else in a group per object or domain, the verb as subcommand:** `trail app list|launch|terminate|
  install`, `trail devices list|start|stop|use|release`, `trail screen-reader status|on|off|rate|do|move|read`,
  `trail integrations toolsets get|set`, `trail wait screen-change|settled|element`, `trail capture
  list|show|image|video|delete`, `trail location …`, `trail network …`. A new group only for a new object or domain;
  a new action on an existing object is a subcommand of its group.
- **Flags:** `--device` (same selectors as `deviceId`, one shared help text), `--json` (one stable result
  envelope), `--confirm` (`trail_confirmation_options.rs`) on every destructive command and every command whose effect
  on a physical device needs the person's yes. A flag mirrors the MCP parameter (`deviceId` ↔ `--device`).
- The JSON envelope's `command` is the dotted path: `tap`, `wait.screen-change`, `device.rotate`,
  `integrations.toolsets.get`.

## Register the pairing

`CLI_COMMANDS` in `rust/crates/trail-mcp/src/skill/cli_commands.rs` has one entry per MCP tool, keyed by the catalog
name: `("get_screen_reader", "trail screen-reader")`, `("release_device", "trail devices release <device> [--confirm]")`.
After changing it, write `Contracts/skill-commands.md` again with `trail guide commands`: Trail Desktop installs that
list. The guides agents read are in `skills/trail*/`; cite a tool there only by its real catalog
name. `cargo test -p trail-mcp --test suite skill` fails when the map's keys differ from the catalog, when a guide names a tool that does not
exist, or when a generated reference grows past its size limit.

## A name is already taken

Apply the rules; never dodge with a suffix (`-gesture`, `_v2`, `_new`).

1. Is it a loop gesture? One verb is one gesture. Two different gestures get two verbs that describe them.
2. Is it device state or configuration? Then it is an object: `get_X`/`set_X` (`get_fold`/`set_fold`,
   `rotate_device` for the action).
3. A variant of an existing object with the same risk? An `operation` value, not a new name.
4. Still ambiguous? Ask in the proposal issue before creating it.
