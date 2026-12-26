# Client

The Swift side of the daemon's clients, used by Trail Desktop and Trail Mobile: `TrailClient` (REST + WebSocket client,
observation topics), `TrailAgentSetup` (installs the agent skill and registers the MCP server, for Trail Desktop),
`TrailMirror` (screen mirror) and `TrailAppUI` (UI shared by both apps; the UI rules are in
[Apps/AGENTS.md](../../Apps/AGENTS.md)). The command line and the MCP server are Rust clients of the same daemon:
[rust/AGENTS.md](../../rust/AGENTS.md).

## Rules

- Anything the apps read or change, the CLI and the MCP server can too, in the same change, through the same route. No
  decision (waiting, settle, re-grounding, state detection) is made here: it comes from the daemon.
- Trail does not limit agents: every choice the apps offer is the CLI's and the MCP server's too.
- Errors carry the daemon's code, reason and details; the apps word them through `TrailErrorWording`.
- `TrailClient` and `rust/crates/trail-client` read the same contract: a new field, route or topic goes in both.
- `TrailAgentSetup` embeds `skills/**` and `Contracts/skill-commands.md` through `TrailSkillPlugin`, and has to install the
  same files `trail integrations` does. After changing an MCP tool or the CLI↔MCP map, write the list again:
  `rust/target/debug/trail guide commands > Contracts/skill-commands.md`; `cargo test -p trail-mcp --test skill` fails when
  it is stale.
- The visible text of `TrailAppUI` follows the apps' rule (`Apps/AGENTS.md`): String Catalog, every language, in the
  same change.

## Tests

| Target | What it proves |
| --- | --- |
| `TrailClientTests` | client calls, topic decoding, models |
| `TrailAgentSetupTests` | agent detection, skill files, MCP registration |
| `TrailMirrorTests` | video decoding, input and geometry of the mirror |
| `TrailAppUITests` | shared UI state and presentation |
