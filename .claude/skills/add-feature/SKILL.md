---
name: add-feature
description: Adds a feature to Trail end to end, the same in every client. Covers the accepted proposal it needs first, product logic in TrailRuntime/TrailCoreAPI, contract changes in Contracts/openapi.yaml and websocket.yaml, live UI state through a /v0/observations topic, the CLI command and MCP tool for anything the UI reads or changes (names, toolsets, hints, the CLI↔MCP map, budgets), system permissions behind the intent gate, localized text, tests per layer and proof on a device. Use when adding or changing a capability, an MCP tool, a `trail` command, subcommand or flag, a parameter, a toolset, or anything the Desktop or Remote app shows or changes. Load before choosing a name.
---

# Add a feature

A feature is done when a person in the app, an agent over MCP and a script over the CLI can all do it, through the
same code underneath, and someone else can see it work. Copy this checklist into your notes and work through it in
order:

```
- [ ] 1. Proposal issue labeled `accepted`; scope and names agreed there
- [ ] 2. Product logic in TrailRuntime/TrailCoreAPI, once
- [ ] 3. Contract changed in Contracts/ first (REST, WebSocket, observation topic)
- [ ] 4. Daemon serves it; state that changes outside the app is a topic on /v0/observations
- [ ] 5. CLI command and MCP tool, named by the rules, in the same change
- [ ] 6. App UI with existing components; text through the String Catalog
- [ ] 7. System permissions only after a user gesture (intent gate)
- [ ] 8. Tests at each layer you touched; budgets and catalog tests green
- [ ] 9. Seen working on a simulator or emulator, with evidence
- [ ] 10. Pull request linking the proposal
```

## 1. Start from an accepted proposal

- Open a feature request first (CONTRIBUTING.md, "Propose a feature"). A feature pull request without an issue
  labeled `accepted` is closed with a pointer to open one.
- Settle in the issue what the rules below leave open: a new toolset, a new top-level CLI group, a new tool in
  `basic` or the always-load set, a rename, a ceiling you would need to raise. Ask the maintainers there; do not
  decide it in the pull request.
- Before writing code, look for an open pull request on the same thing and for the closest existing feature. Reuse
  its mechanism instead of building a parallel one.

## 2. Product logic once, in the core

- Waiting, settle detection, re-grounding, fingerprints, state detection and every other decision live in
  `Sources/Core/TrailRuntime` or `Sources/Core/TrailCoreAPI`. The daemon, the CLI, the MCP server and the apps
  consume it; none of them carries its own copy of a heuristic.
- Device work goes through `DeviceSession`, the single device runtime. Consumers get session-scoped capabilities
  through `DeviceSessionAccess` (`Sources/Core/TrailRuntime/Session/SessionHandle.swift`); a finite operation
  releases the session in `finally`. No facade over everything, no fallback transport kept "just in case".
- Platform work goes in the provider (`Sources/Platforms/iOS`, `Sources/Platforms/Android`) behind the same
  capability, so both platforms answer the same question. A platform that cannot do it says so with a clear error.
- `TrailCoreAPI` and `TrailAPITypes` are contracts: never expose a type or concept of an external engine there.
- Coordinates are normalized to `0.0...1.0`. An expected, non-fatal error is caught explicitly and logged at debug
  level with context; never a silent `catch`.
- Settle detection after an action belongs in that action's response. Do not add a separate endpoint or wait tool
  for it.

## 3. Contract first

The protocol's source is `Contracts/` (`Contracts/README.md`), schema → Swift: REST in `Contracts/openapi.yaml`,
persistent channels and observation topics in `Contracts/websocket.yaml`. Swift bindings are generated at build
time; nothing generated is committed. Interactive traffic uses the persistent WebSocket channel; REST is for
bootstrap, diagnostics and directed operations. Steps and checks:
[references/contracts-and-topics.md](references/contracts-and-topics.md).

## 4. Live state reaches the UI as a topic

Anything that can change outside the app (the CLI, the MCP server, an agent, another client, the device) reaches
the UI as a topic on `/v0/observations`: a snapshot on subscribe, then every change. The UI never polls. Declare it
under `x-trail-topics` in `Contracts/websocket.yaml`, register an `ObservationTopicDescriptor` in
`ObservationTopicRegistry.standard` (`Sources/Server/TrailDaemon/Observations/`), add the client topic in
`TrailObservationTopic.swift`; details in the same reference.

## 5. CLI and MCP in the same change

Anything the UI reads or changes, the CLI and the MCP server can too, in the same pull request, calling the same
client code. The names are the product's contract with agents and scripts. **Read
[references/naming.md](references/naming.md) before you choose one** and
[references/agent-surface.md](references/agent-surface.md) for toolsets, hints, destructive tools and budgets.

Where things go:

- MCP tools: `Sources/Client/TrailMCP/Tools/*.swift`, toolsets in `TrailMCPToolsets.swift`, shared schema helpers
  in `TrailMCPToolSupport.swift`.
- CLI: `Sources/Client/TrailCommandLine/` (root `TrailCommand.swift`), with `--device`, `--json` and, where the
  effect needs a yes, `TrailConfirmationOptions`.
- The CLI↔MCP map: `cliCommands` in `Sources/Client/TrailMCP/Skill/TrailSkill.swift`, one entry per tool, and the
  agent guides in `TrailSkillContent.swift`.

## 6. The apps

- Use the existing components (`Sources/Client/TrailAppUI`, `Apps/TrailDesktop/Sources/Views/Components`). No new
  visual styles, no hardcoded colors, spacing or radii, no colored side borders as state accents. A component that
  lacks a variant gets the variant.
- No hardcoded user-visible text: load the `localize-ui-text` skill before touching any string. English first,
  then pt-BR and zh-Hans.
- The app reads live state from the topic (step 4) and changes it through the same client call the CLI uses.

## 7. System permissions only after a user gesture

Trail never triggers a macOS, iOS or Android permission prompt on its own (opening the app, starting the daemon,
listing devices). Code that touches a protected API waits on the intent gate in `TrailRuntime`: see
`LocalNetworkIntent` and `SystemAudioRecordingIntent` in `Sources/Core/TrailRuntime/Device/`. Only an explicit user
gesture calls `grant()`; startup only `restore`s a past grant. A new protected API gets the same kind of gate.

## 8. Tests per layer

Load the `write-tests` skill. Test each decision once, in the core, at the cheapest level that proves it; each
surface only proves it calls the core and shapes the answer:

| Layer | Target |
| --- | --- |
| Core logic | `TrailRuntimeTests`, `TrailToolsTests` |
| Platform providers | `TrailIOS*Tests`, `TrailAndroid*Tests` |
| Daemon routes and topics | `TrailDaemonTests` (including `ObservationTopicContractTests`), `TrailWireContractTests` |
| Client calls and topic decoding | `TrailClientTests` |
| CLI output and envelope | `TrailCLITests` |
| MCP tool, catalog, budgets, skill map | `TrailMCPTests` |
| CLI and MCP subprocesses on macOS | `TrailExecutableTests` in the `Executables` package |
| App logic that cannot move to a package | `Apps/TrailDesktop/Tests` |

Touched the MCP surface? Run the whole target once before you open the pull request:
`timeout 1200 swift test --filter 'TrailMCPTests\.'`. On macOS, also check the built CLI with
`timeout 900 swift test --package-path Executables --filter '^TrailExecutableTests\.'`.

## 9. See it work

Build your own daemon and CLI and drive the feature on a simulator or emulator with Trail itself: load the
`verify-on-device` skill. Anything a person sees gets a before/after capture (fix-bug's
[references/evidence.md](../fix-bug/references/evidence.md)).

## 10. Pull request

Link the accepted proposal. Say what a person, an agent and a script can now do, the names you added (tool,
command, flags, topic), how you tested each layer and the result, the evidence, and the `trail mcp catalog` numbers
before and after when the MCP catalog changed. Commit as `feat(<area>): <what it adds>`.

## Related skills

- `verify-on-device`: run your build against a simulator or emulator.
- `write-tests`: levels, fakes, waiting on signals, naming.
- `localize-ui-text`: any text a person sees.
- `fix-bug`: when the work turns out to be a fix.
