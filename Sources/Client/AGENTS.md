# Client

The daemon's clients in Swift: `TrailClient` (REST + WebSocket client, observation topics, brief result types),
`TrailCommandLine` (the `trail` CLI), `TrailMCP` (the MCP server `trail mcp`), `TrailMirror` (screen mirror) and
`TrailAppUI` (UI shared by both apps; the UI rules are in [Apps/AGENTS.md](../../Apps/AGENTS.md)).

## One surface, three clients

- Anything the apps read or change, the CLI and the MCP server can too, in the same change, calling the same
  `TrailClient` code. No decision (waiting, settle, re-grounding, state detection) is made here: it comes from
  `TrailRuntime`/`TrailCoreAPI` through the daemon.
- Trail does not limit agents: every choice the apps offer is the CLI's and the MCP server's too, including what
  opens this Mac to other devices (remote access, network sharing).
- A test never waits for a person who is not there. Over MCP Trail asks only when an effect leaves the test device
  (opening this Mac to other devices, taking a device from someone else) or cannot be undone, whoever is calling
  (`TrailMCPHumanInput`). A question without an answer within the limit runs nothing and the agent goes on
  (`confirmation_unanswered`). Tool descriptions and guides follow the same rule: they never tell an agent to ask
  before using a toolset, a permission, the camera, the location or the sound of the test device.
- Names of tools, commands, subcommands and flags are a contract with agents and scripts. Load the `add-feature`
  skill and read `references/naming.md` before adding, renaming or removing one, or changing a parameter;
  `references/agent-surface.md` covers toolsets, hints, always-load, destructive tools and budgets.
- Where things go:
  - MCP tools: `TrailMCP/Tools/*.swift`; toolsets in `TrailMCP/TrailMCPToolsets.swift`; schema and hint helpers in
    `TrailMCP/TrailMCPToolSupport.swift`.
  - CLI: `TrailCommandLine/` (root `TrailCommand.swift`); every device command takes `--device` and `--json`, and
    an effect that needs a yes takes `--confirm` (`TrailConfirmationOptions`).
  - The CLI↔MCP map: `cliCommands` in `TrailMCP/Skill/TrailSkill.swift`, one entry per tool; the agent guides in
    `skills/trail*/SKILL.md` and `skills/trail*/references/*.md` at the package root, embedded by `TrailSkillPlugin`.

## Responses

- Results are brief: the `*Brief` types in `TrailClient/Models/Brief/` are built once and serialized by MCP and
  printed by the CLI (`TrailCommandLine/TrailBriefDescriptions.swift`), so both say the same thing. Add a field to
  the brief type, not to one surface.
- Every MCP tool declares an `outputSchema` that describes the short response.
- Errors carry the daemon's code, reason and details. Say what to do next (the `remediation` detail, the
  `confirmation_required` effect and summary) instead of a bare failure; the CLI prints details through
  `TrailCommandErrorDetails`, the apps word errors through `TrailErrorWording`.
- **The CLI and the MCP server are English only, and not localized.** Everything an agent or a script reads (tool
  descriptions, server instructions, skill text, CLI output, error messages) is English, whatever the Mac's language,
  so agents, scripts and parsers see one stable text. Don't put their text in a String Catalog.
- `TrailAppUI` is the exception: it is UI shared by the two apps, so its visible text follows the apps' rule
  (`Apps/AGENTS.md`): String Catalog, every language, in the same change.

## Tests

| Target | What it proves |
| --- | --- |
| `TrailClientTests` | client calls, topic decoding, brief types |
| `TrailCLITests` | CLI output, `--json` envelope, errors |
| `TrailExecutableTests` in `Executables` | the built CLI's MCP catalog, stdio handshake, EOF and signals |
| `TrailMCPTests` | each tool over `FakeTrailMCPClient`, catalog, toolsets, hints, budgets, the CLI↔MCP map |
| `TrailAppUITests` | shared UI state and presentation |

- For CLI or MCP subprocess checks on macOS, run
  `timeout 900 swift test --package-path Executables --filter '^TrailExecutableTests\.'`.
  The root package tests the command parser and client identity without starting the CLI.
- Touched the MCP surface? Run the whole target once before opening a pull request:
  `timeout 1200 swift test --filter 'TrailMCPTests\.'`. The catalog and budget tests
  (`TrailMCPToolsetTests`, `TrailMCPToolContractTests`, `TrailMCPServerTests`, `TrailSkillTests`) fail when a tool
  is missing a toolset, a hint, a map entry, or grows past a byte ceiling. Shrink the text; don't raise the ceiling.
- Changed a tool in `basic` or the always-load set? Put `trail mcp catalog` before and after in the pull request.
