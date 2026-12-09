# Contracts and observation topics

## Contract first

The protocol's source is `Contracts/` (see `Contracts/README.md`). The flow is schema → Swift:

- REST routes, errors and shared payloads: `Contracts/openapi.yaml`. The Swift types and the client/server bindings
  are generated at build time by the `OpenAPIGenerator` SwiftPM plugin into `.build/plugins/`; nothing generated is
  committed. Edit the YAML, then build; map the generated types to internal models explicitly in the client and the
  daemon. To read the generated code:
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
2. Register it in the daemon: one `ObservationTopicDescriptor` in
   `Sources/Server/TrailDaemon/Observations/ObservationTopics+<Name>.swift`, added to
   `ObservationTopicRegistry.standard`. `ObservationTopics+Toolsets.swift` is a small example. Push from the
   source of change (`SignaledObservationSource` with a `signals:` stream); a timer read is a last resort and is
   listed in `ObservationPollExceptions`.
3. Add the client side in `Sources/Client/TrailClient/Observations/TrailObservationTopic.swift`; the app subscribes
   through `TrailClient.observe(_:)`.
4. `ObservationTopicContractTests` (in `TrailDaemonTests`) fails when the contract and the registry differ.
