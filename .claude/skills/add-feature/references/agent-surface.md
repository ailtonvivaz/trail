# Toolsets, hints, destructive tools and budgets

## Toolsets

Defined in `rust/crates/trail-mcp/src/toolsets.rs`; ids and summaries in `TrailToolset` (`values.rs`). The apps know the
ids through `Sources/Client/TrailClient/TrailClient+Toolsets.swift`. Every published tool is in exactly one toolset.

| id | What fits |
| --- | --- |
| `basic` (always on) | the loop (snapshot, gestures, waits, screenshot), devices and apps, the toolset tools |
| `device` | sessions and ownership, wireless, fold, rotation, permissions, biometrics, region, accessibility settings, erase/export app |
| `inspector` | accessibility tree, app data, deep links, clipboard |
| `screen-reader` | reading and driving VoiceOver/TalkBack |
| `location-camera` | simulated location, place search, trips and saved places, camera and microphone sources, sound output |
| `network` | proxy, traffic, flows, network conditions, network sharing, React Native |
| `logs` | app logs, crashes, performance, waits for state changes |
| `capture` | videos, the capture library and its settings, scenarios |
| `advanced` | Trail itself: daemon, doctor, platform setup, diagnostics, quit settings, web mirror, stream, remote access, command link, Simulator services |

- Toolsets filter only the MCP server. The CLI always has every command and is the agent's path when a toolset is
  off. `trail mcp --toolset <id>` pins one run; `trail integrations toolsets set` and Trail Desktop change the
  saved setting every session starts with. `set_toolsets` changes only the session that calls it, without asking
  the person, and the saved setting too with `save: true`.
- Pick the toolset by the object the tool works on. Never put a tool in `basic` for convenience: a new loop tool is
  rare and is agreed in the proposal issue first. `basic` stays at 40 tools or fewer.
- A new toolset is agreed in the proposal issue first. It needs an id, a one-line English summary and its
  tools.

## Always-load

The catalog (`rust/crates/trail-mcp/src/catalog.rs`) marks the tools a client loads upfront
instead of behind tool search (`_meta["anthropic/alwaysLoad"]`): `snapshot`, `tap`, `type_text`, `swipe`,
`scroll`, `list_devices`. The test `only_the_core_loop_tools_ask_to_be_loaded_upfront` pins them. Do not add one without agreement in the
proposal issue: every always-load byte is paid in every conversation.

## Descriptions

- Say what the tool does, when to use it and which tool to use instead ("To replace a value use fill"), with the
  useful words first: clients search tools by them.
- Hard limit 4,096 characters per description (test); aim well below, above all in `basic`. Cite other tools only
  by their real catalog names.
- Everything an agent reads (descriptions, the skill text, the server instructions) is English.

## Hints

Every tool states all four hints through `read_only_annotations(title)` or
`mutating_annotations(title, destructive, idempotent)` (`rust/crates/trail-mcp/src/support.rs`):

- A name that starts with `get_`, `list_`, `probe_` or `wait_for_` (and `snapshot`, `take_screenshot`) is
  read-only, and a read is never destructive.
- `destructive` only when an operation deletes something saved (an app's data, a capture, a stored place);
  `idempotent` only when repeating every operation with the same arguments is safe.
- `openWorldHint` is `false`: Trail reaches only the device, the local daemon and files on this Mac.
- Tools declare an `outputSchema` that describes the short response. Changing that policy is a question for the
  proposal issue.

## Destructive and interrupting tools

A destructive or interrupting tool is a tool of its own (see [naming.md](naming.md)), and it is registered in two
places in the same change:

1. `DESTRUCTIVE` or `INTERRUPTING` in `rust/crates/trail-mcp/tests/tools/tool_contract.rs`.
2. `rust/crates/trail-mcp/src/human_input.rs`, only when the person has to say yes: `requires_confirmation` when Trail
   knows it from the call, or nothing there when the daemon decides per call (an effect on a physical device).

Ask only when the effect leaves the test device or cannot be undone: permissions, camera, location, sound and
toolsets never ask, nor does erasing app data on a simulator or an emulator. A question waits two minutes
(`DEFAULT_QUESTION_LIMIT`); without an answer nothing runs and the agent reads
`confirmation_unanswered`, so a test nobody is watching goes on.

The matching CLI command takes `--confirm` (`trail_confirmation_options.rs`).

## Budgets

The agent's context is a budget: every tool costs tokens in every client. `trail mcp catalog` prints the bytes of
the always-load set, the visible `basic` catalog, its largest tool, the server instructions and the output schemas;
`rust/crates/trail-mcp/tests/catalog.rs` compares them with the recorded numbers. Keep every input schema at 5 KiB or less.

Touched the description or schema of a tool in `basic` or the always-load set? Run `trail mcp catalog` before and
after and put both numbers in the pull request. The numbers grew? Shrink the text; a recorded number goes up only
with agreement in the proposal issue.

## Tests to run

In `rust/crates/trail-mcp/tests`:

- `tools/toolset.rs` and `tools/tool_contract.rs`: toolsets, hints, description length, destructive and interrupting
  lists, always-load set.
- `catalog.rs`: the recorded catalog and its bytes.
- `skill.rs`: the CLI↔MCP map, `Contracts/skill-commands.md` and the guides.
- The file of the tool you added, `tools/<name>.rs`.

Run the whole crate once before you open the pull request: `(cd rust && cargo test -p trail-mcp)`.
