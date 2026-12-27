# Contracts

The source of Trail's public protocol. The flow is schema → Rust and Swift: change the YAML first, then the code that serves
and consumes it. `README.md` here is the full reference of the protocol rules.

| File | What |
| --- | --- |
| `openapi.yaml` | REST routes, errors and shared JSON payloads |
| `websocket.yaml` | Persistent channels (session hold, logs, screen stream, network events), the `TRS1` binary envelope and the `/v0/observations` topics (`x-trail-topics`) |
| `daemon-registry.schema.json` | Local discovery between client and daemon (not REST) |
| `fixtures/` | Golden examples of payloads |
| `skill-commands.md` | The CLI command of each MCP tool, written by `trail guide commands`; Trail Desktop installs it with the agent skill |
| `platforms/` | Platform contracts reserved for later |

## Generated code

- Rust: `rust/crates/trail-api/build.rs` generates the types from `openapi.yaml` at build time; `trail-wire` maps them to
  the daemon's domain.
- Swift: `openapi.yaml` is symlinked into three targets: `Sources/Core/TrailAPITypes`, `Sources/Core/TrailCoreAPI`,
  `Sources/Client/TrailClient`. Each has its own `openapi-generator-config.yaml`. Edit
  only `Contracts/openapi.yaml`; never replace a symlink with a copy.
- The `OpenAPIGenerator` SwiftPM plugin generates the Swift at build time into `.build/plugins/`. Nothing generated
  is committed (`GeneratedSources/` is ignored). Map generated types to internal models explicitly in the client. To read the generated code:
  `swift package --allow-writing-to-package-directory generate-code-from-openapi --target TrailAPITypes`.
- Types are generated once in `TrailAPITypes`. A schema `TrailCoreAPI` generates must also be a `typeOverrides` entry
  in `TrailAPITypes`, or it is duplicated: `scripts/openapi-partition-gate.sh --check` (after a build) fails
  otherwise.
- Contract schemas never name an external engine or tool.

## Protocol rules

- `/v0` pins the public major. `X-Trail-Protocol-Version` carries `major.minor`. On one Mac, client and daemon speak
  only the same version and fail closed with `protocol_mismatch`. Trail Mobile may be older: the remote listener speaks
  `ProtocolVersion.minimum` to `current` and answers in the version asked for. Versions only go up.
- Before changing anything Trail Mobile reaches, classify it with "Compatibility with Trail Mobile" in `README.md`.
  Adding never disconnects an older app; a change that breaks raises `minimum` and needs the maintainer's agreement.
- `info.version` in `openapi.yaml`, `ProtocolVersion` in `rust/crates/trail-api/src/version.rs` and
  `TrailProtocolVersion` in `Sources/Client/TrailClient/Models/TrailClientModels.swift` move together; the checks in
  `Tests/Repository` fail otherwise.
- Interactive traffic uses the persistent WebSocket channel. REST is for bootstrap, diagnostics and directed
  operations. Settle detection after an action is in that action's response, not a separate route.
- Coordinates in payloads are normalized to `0.0...1.0`.
- Errors are a `TrailError`: a closed `ErrorCode`, a message, `retryable` and key/value `details` that say what to
  do next.

## Adding a route or a topic

Follow the `add-feature` skill, `references/contracts-and-topics.md`. In short:

1. Route: add it to `openapi.yaml`, build, serve it in
   `rust/crates/trail-daemon-operations`, call it from `trail-client` (CLI and MCP) and `TrailClient` (apps).
2. Topic: declare it under `x-trail-topics` in `websocket.yaml`, register an `ObservationTopicDescriptor` in
   `rust/crates/trail-daemon/src/observations/topics/`, add the client side in
   `rust/crates/trail-client/src/observations/topics.rs` and
   `Sources/Client/TrailClient/Observations/TrailObservationTopic.swift`. `trail-daemon --test suite observation_topics` fails
   when the contract and the registry differ.
3. Update the fixtures whose payload changed.

```sh
(cd rust && cargo test -p trail-api -p trail-wire && cargo test -p trail-daemon --test suite observation_topics)
timeout 900 swift test --filter 'TrailClientTests'
```
