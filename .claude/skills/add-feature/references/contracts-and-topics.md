# Contracts and observation topics

## Contract first

The protocol's source is `Contracts/` (see `Contracts/README.md`). The flow is schema → Rust and Swift:

- REST routes, errors and shared payloads: `Contracts/openapi.yaml`. The types are generated at build
  time, for Rust by `rust/crates/trail-api/build.rs` and for the apps by the `OpenAPIGenerator` SwiftPM plugin (into
  `.build/plugins/`); nothing generated is committed. Edit the YAML, then build; map the generated types to internal
  models explicitly in `trail-wire` and in `TrailClient`. To read the generated Swift:
  `swift package --allow-writing-to-package-directory generate-code-from-openapi --target TrailAPITypes`.
- A schema generated in `TrailCoreAPI` must also be a `typeOverrides` entry in `TrailAPITypes`;
  `scripts/openapi-partition-gate.sh --check` fails otherwise.
- Persistent channels and observation topics: `Contracts/websocket.yaml` (`x-trail-topics`).
- Golden examples in `Contracts/fixtures/`: update the ones whose payload you change.
- Interactive traffic uses the persistent WebSocket channel; REST is for bootstrap, diagnostics and directed
  operations.

## A topic for live state

Anything that can change outside the app (the CLI, the MCP server, an agent, another client, the device) reaches
the UI as a topic on `/v0/observations`: a snapshot on subscribe, then every change. The UI never polls.

1. Declare the topic in `Contracts/websocket.yaml` under `x-trail-topics` (name, `state` or `flow`, `global` or
   `device` scope, params, payload schema).
2. Register it in the daemon: one `ObservationTopicDescriptor` in `rust/crates/trail-daemon/src/observations/topics/`.
   `sound_output.rs` is a small example. Push from the source of change (`SignaledObservationSource`); a timer read is a
   last resort and is listed in `ObservationPollExceptions`.
3. Add the client side in `rust/crates/trail-client/src/observations/topics.rs` and in
   `Sources/Client/TrailClient/Observations/TrailObservationTopic.swift`; the app subscribes
   through `TrailClient.observe(_:)`.
4. `(cd rust && cargo test -p trail-daemon --test suite observation_topics)` fails when the contract and the registry differ.
