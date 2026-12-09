# Daemon wire

> Derived from refactor-tests ("route handlers"; MIT, Copyright (c) 2026 Marek Kirejczyk); see
> `../LICENSE.txt`.

A **wire test** proves the daemon as a client sees it: REST `/v0` request, message on the
`/v0/observations` WebSocket, mirror channel, MCP stdio. The daemon runs **whole and real**
(`DaemonRuntimeService` → `DaemonApplication` → handler/routes), with the outside world swapped out:
platform adapters (`FakeSessionAdapter`), fake tool providers, `FakeRuntimeClock`, `FakeIDGenerator`. No
device involved.

The handler stays thin: what it validates, maps or encodes is a pure function (`pure-functions.md`), so
the wire covers each outcome once, not each case.

## Two sub-levels

| Sub-level | How | Proves | Cost |
|---|---|---|---|
| **In-process handler** | calls the generated handler (`DaemonOpenAPIHandler.<op>(.init(headers:body:))`) over the real `DaemonApplication` | status, body, protocol header, error mapping (`TrailError` → code), effects on the runtime | cheap: the default |
| **Real socket** | daemon listening on an ephemeral port/temporary `TRAIL_HOME`, real client (HTTP/WS) | transport: WS upgrade, framing, backpressure, closing, caller cancellation, registry security | expensive: only what the handler does not prove |

Start with the handler; go to the socket only for what is transport. A socket test that only checks a
response body moves down to the handler.

## Rules

1. **Whole daemon, fakes only at the edge.** Real `DaemonApplication`, built by a file-level
   `Fixture.make()` with fake adapters and providers. Never a real user daemon: a real socket always uses
   its own temporary `TRAIL_HOME`, never a developer's data folder, never kill/restart a running Trail.
2. **Black box through the wire interface.** The test talks only through the handler/socket. Internal
   effects show up through a **follow-up request** (the session snapshot, the observation topic) or
   through what the edge fake received — never by reading private runtime state.
3. **The request is in the test.** Build the call in the `@Test` (operation, headers with
   `xTrailProtocolVersion`, body). Helpers only arrange (open a hold, put a device in the fake).
4. **Arrange through the front door.** Reach state through the routes themselves or through the fake (an
   event the adapter emits). Time: advance the `FakeRuntimeClock`.
5. **Isolated data.** Each test uses its own device/IDs (unique `nativeIdentifier`). A new fixture per
   test (Swift Testing already gives a new instance); if a file shares a daemon for cost reasons, reads
   only, and say so in the report.
6. **Always shut down.** Every test ends with an awaited `beginShutdown()` — including on the failure path
   (`defer`/`closingOnExit`), otherwise a task leaks and the next test pays for it.
7. **Observation by signal.** Wait for the topic event (snapshot on subscribe + each change) by reading the
   stream until the expected event, with `.timeLimit` as a safety net; never sleep between action and
   read. Negative proof ("nothing published"): publish a marker event afterwards and check that it is the
   next one.
8. **One example per test.** One request under test; follow-ups only observe.

## Cases

For each route/operation/topic, one test for each that applies:

- **Each status/error** the operation answers, once (`ok`, `notFound`, `conflict`, incompatible
  protocol…). Each extra reason for the same error is a pure-function or service test.
- **Each outcome**: what each edge fake received and what the follow-up shows, including the request that
  changes nothing.
- **Ownership/lease**: the finite operation releases the session when it ends (success and error); the
  long one keeps it until its terminal state (the device-session ownership model).
- **Adapter/provider failing** and what the client receives.
- **Observation topic**: snapshot on subscribe, one change, and end/error of the topic.
- **Protocol version**: missing/old header once per route family.
- **Each configuration the handler itself reads**, present and absent.

## Speed

**Budget: 100 ms per test** (in-process handler usually stays under 10 ms). Common causes:

- **Sleep** in the test or in a fake.
- **Real timeout/backoff** in the daemon: make it a shortened setting or an injected clock.
- **Un-awaited shutdown** from a previous test competing for CPU.
- **Real socket** where the handler was enough.
- **Heavy fixture** (runtime with many adapters/providers) when the test uses one.

## Names

- `@Suite("<Family> wire")` or `@Suite("POST /v0/device-stops")`.
- `@Test` starts with the outcome: `"ok: stop releases the hold first"`, `"notFound: unknown device"`.

## Shape

```swift
@Test("ok: device stop releases the hold before the provider stops")
func stopReleasesHold() async throws {
    let fixture = try Fixture.make()
    try await closingOnExit({ _ = await (await fixture.application.beginShutdown()).value }) {
        _ = try await fixture.application.openSessionHold(/* … */)

        let output = try await fixture.handler.stopDevice(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocol.current),
            body: .json(.init(deviceId: fixture.device.deviceID.rawValue))
        ))

        let body = try #require(output.ok).body.json
        #expect(body.device.observedState == .stopped)
        #expect(await fixture.adapter.recordedStages() == [.stop, .shutdown])
    }
}
```

`closingOnExit` (`TrailRuntimeTestSupport`) awaits the shutdown on every exit path; `defer` cannot,
because the shutdown is `async`.
