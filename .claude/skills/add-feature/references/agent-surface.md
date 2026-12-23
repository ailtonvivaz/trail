# Toolsets, hints, destructive tools and budgets

## Toolsets

Defined in `Sources/Client/TrailMCP/TrailMCPToolsets.swift` (`toolNames`, `summary`); ids in `TrailToolset`
(`Sources/Client/TrailClient/TrailClient+Toolsets.swift`). Every published tool is in exactly one toolset.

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
| `advanced` | Trail itself: daemon, doctor, platform setup, diagnostics, quit settings, stream, remote access, command link, Simulator services |

- Toolsets filter only the MCP server. The CLI always has every command and is the agent's path when a toolset is
  off. `trail mcp --toolset <id>` pins one run; `trail integrations toolsets set` and Trail Desktop change the
  saved setting every session starts with. `set_toolsets` changes only the session that calls it, without asking
  the person, and the saved setting too with `save: true`.
- Pick the toolset by the object the tool works on. Never put a tool in `basic` for convenience: a new loop tool is
  rare and is agreed in the proposal issue first. `basic` stays at 40 tools or fewer.
- A new toolset is agreed in the proposal issue first. It needs an id, a one-line English `summary` and its
  `toolNames`.

## Always-load

`TrailMCPToolCatalog.alwaysLoadToolNames` (`TrailMCPToolSelection.swift`) marks the tools a client loads upfront
instead of behind tool search (`_meta["anthropic/alwaysLoad"]`): `snapshot`, `tap`, `type_text`, `swipe`,
`scroll`, `list_devices`. The test `driveLoopLoadsUpfront` pins them. Do not add one without agreement in the
proposal issue: every always-load byte is paid in every conversation.

## Descriptions

- Say what the tool does, when to use it and which tool to use instead ("To replace a value use fill"), with the
  useful words first: clients search tools by them.
- Hard limit 4,096 characters per description (test); aim well below, above all in `basic`. Cite other tools only
  by their real catalog names.
- Everything an agent reads (descriptions, the skill text, the server instructions) is English.

## Hints

Every tool states all four hints through `TrailMCPToolSupport.readOnlyAnnotations(title:)` or
`TrailMCPToolSupport.mutatingAnnotations(title:destructive:idempotent:)`:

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

1. `destructiveTools` or `interruptingTools` in `Tests/Client/TrailMCPTests/TrailMCPToolContractTests.swift`.
2. `TrailMCPHumanInput` (`Sources/Client/TrailMCP/TrailMCPHumanInput.swift`), only when the person has to say yes:
   `confirmedTools` when every call needs it (plus `reversibleConfirmedTools` when the effect is disruptive but not
   irreversible), `confirmedCalls` when only some operations do, or `daemonConfirmedTools` when the daemon decides per
   call (an effect on a physical device).

Ask only when the effect leaves the test device or cannot be undone: permissions, camera, location, sound and
toolsets never ask, nor does erasing app data on a simulator or an emulator. A question waits two minutes
(`TrailMCPServer.defaultQuestionLimit`); without an answer nothing runs and the agent reads
`confirmation_unanswered`, so a test nobody is watching goes on.

The matching CLI command takes `--confirm` (`TrailConfirmationOptions`).

## Budgets

The agent's context is a budget: every tool costs tokens in every client. `basicToolsetDefinitionBudget` in
`Tests/Client/TrailMCPTests/TrailMCPServerTests.swift` caps the always-load set, the visible `basic` catalog, its
largest tool, the server instructions and the output schemas, and keeps every input schema at 5 KiB or less. It
measures the same report `trail mcp catalog` prints.

Touched the description or schema of a tool in `basic` or the always-load set? Run `trail mcp catalog` before and
after and put both numbers in the pull request. Over a ceiling: shrink the text, do not raise the ceiling without
agreement in the proposal issue.

## Tests to run

The root package covers these cases in `TrailMCPTests`.

- `TrailMCPToolsetTests`: one toolset per tool, summaries, all four hints.
- `TrailMCPToolContractTests`: description length, destructive and interrupting lists, always-load set.
- `TrailMCPServerTests` (`basicToolsetDefinitionBudget`): byte ceilings.
- `TrailSkillTests`: the CLI↔MCP map and the guides.
- The test file of the tool you added (`Tests/Client/TrailMCPTests/TrailMCP<Name>ToolTests.swift`), over
  `FakeTrailMCPClient`.

Run the whole target once before you open the pull request: `timeout 1200 swift test --filter 'TrailMCPTests\.'`.
On macOS, run `timeout 900 swift test --package-path Executables --filter '^TrailExecutableTests\.'`
to verify the catalog and stdio behavior of the built CLI.
