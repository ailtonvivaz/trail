# Services with fakes

> Derived from refactor-tests (MIT, Copyright (c) 2026 Marek Kirejczyk); see `../LICENSE.txt`.

A **service test** builds the type under test (actor, class, controller) with a **fake** for each
dependency that leaves the process, calls a public method, and checks what came back and what each fake
holds. Everything inside the process runs for real.

In Trail: tools and providers over `DeviceSession` with `FakeSessionAdapter`; `RuntimeCoordinator` and
capabilities with fake adapters; Desktop controllers over a fake `Desktop*Service`; MCP and CLI over a fake daemon. **Port** = a Trail protocol (`PlatformAdapter`,
`RuntimeClock`, `TrailClient`…). The service stays thin: each decision is a pure function
(`pure-functions.md`), so here each outcome is covered once, not each case of the decision.

## Rules

1. **Real inside, fake at the edge.** Pure functions and other services run for real. Only what leaves the
   process (subprocess, `simctl`/`adb`, network, daemon socket, disk when it is not the subject) gets a
   fake. Build the service in the suite's `init()` or in a file-level `static func make()`, never from a
   singleton/global config.
2. **One fake per port, conforming to the protocol.** The fake is a type that conforms to the Trail
   protocol, keeps what it received in readable properties (`private(set) var`, or `Mutex` + getter) and
   returns fixed responses. Never fake a third-party SDK type (NIO, GRPC, Hummingbird): fake the Trail
   port that wraps it. No subclassing to override a method. One fake per area, shared — but the ones in
   `trail_base::testing` and `trail_session::testing` are a contract shared across contributors (see SKILL.md "Shared test support").
3. **The fake passes the contract.** A fake of a port does what the port guarantees and nothing more. When a
   conformance harness exists (`RuntimeConformanceHarness`), it runs against the fake and against the real
   one; a case the fake fails is a fake to fix, never a case to skip. A guard in the fake with no case in
   the contract: add the case.
4. **State, not calls.** Assert what the method returned, then the state of each fake that changed, in
   full. Calls are asserted only for a port that changes the world (input sent to the device, `adb`/`simctl`
   command, file written), as the whole recorded list. Never assert that a read was or was not made, unless
   the read is the requirement (cost, rate limit, "no polling"): then the fake counts and the test name
   says why.
5. **Time and IDs are arguments.** The service receives `RuntimeClock` and ID generators through `init`; the
   test uses `FakeRuntimeClock`/`FakeIDGenerator` and writes the values. Never waits for real time (SKILL.md
   **Time and waiting**).
6. **Arrange through the front door.** Reach a state by calling the service's own methods, or by putting
   data in the fake when no method creates it. Never read/write private state (not even via `@testable`).
7. **New fakes per test.** Swift Testing creates one suite instance per test: build fakes in the suite's
   `init()` or inside the test. No shared `static var`/`nonisolated(unsafe)`.
8. **One example per test.** One call under test per `@Test`.
9. **Concurrency is a case, not an accident.** Ordering between tasks is forced with
   `FakeStageBarrier`/continuations (close the barrier, fire, `waitForArrivals`, open), never with sleep or
   `Task.yield()` in a loop.

## Cases

For each public method, one test for each that applies:

- **Each outcome**: each kind of response, with the writes/sends that go with it, including the call that
  changes nothing (unknown device, session already closed, app not installed).
- **Each dependency failing**: each fake that can throw, and what the caller gets, what was left written,
  and what was logged (the `TrailLogging` test logger, asserting the error and the context). A best-effort
  failure has a log — no log is a bug to report.
- **Repetition**: the same call twice (double click, agent retry) and a call after another one that failed
  midway.
- **Cancellation** (actors/async): cancelling midway releases the session/lease (`finally` of the
  `DeviceSession`) and leaves no continuation hanging.
- **Concurrency**: two simultaneous calls, ordered by a barrier, for each exclusion guarantee
  (owner/lease, serial queue).
- **Time passing**, when the answer depends on it: one example on each side, advancing the fake clock. The
  boundary edges belong to the pure function that decides.
- **Each configuration read**, present and absent.

## Speed

**Budget: 5 ms per test with fakes; 50 ms for a test that still uses a real resource** (subprocess, real
disk, socket) — each one a candidate to move down to fakes. Common causes:

- **Real subprocess** (`Process`, `adb`, `simctl`) where a fake fits.
- **Real sleep/timer** instead of a fake clock or a signal.
- **Real timeout/backoff** in the code: make it a setting the test shortens, or an injected clock.
- **Heavy `init()`** (large fixture per test, whole runtime construction).

## Names

- `@Suite("Type")`, nested suite per method when there are several.
- `@Test("…")` names the example: `"An order with one item"`, `"An unknown device"`, `"adb down"`.

Reading only the `@Suite`/`@Test` lines should list every method and every outcome.

## Shape

```swift
@Suite("Order service")
struct OrderServiceTests {
    let clock = FakeRuntimeClock(now: 1_000)
    let payments = FakePayments()
    let service: OrderService

    init() {
        // FakeIDGenerator gives "<prefix>-1", "<prefix>-2"… in order.
        service = OrderService(payments: payments, clock: clock, ids: FakeIDGenerator())
    }

    @Test("An order with one item")
    func oneItem() async throws {
        let placed = try await service.place(Order(items: [Item(sku: "mug", quantity: 1)]))

        #expect(placed == Placed(id: "order-1", total: 1200))
        #expect(payments.charges == [Charge(orderID: "order-1", amount: 1200)])
    }

    @Test("Payments down")
    func paymentsDown() async {
        payments.failNext(with: PaymentsError.unavailable)

        await #expect(throws: PaymentsError.unavailable) {
            try await service.place(Order(items: [Item(sku: "mug", quantity: 1)]))
        }
        #expect(payments.charges == [])
    }
}
```
