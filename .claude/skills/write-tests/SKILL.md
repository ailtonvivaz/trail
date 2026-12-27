---
name: write-tests
description: Writes and reviews tests in the Trail repository, in Rust (daemon, CLI, MCP server) and Swift Testing (the apps and their packages), at the fastest level that proves the behavior. Gives the level ladder (pure function, service with fakes, file round trip, daemon wire, system resource, live device, hosted Desktop), the rules and required cases for each kind, assertions on whole values, waiting on signals instead of sleeping, injected clocks, speed by construction, and naming. Use when adding or changing a test, writing a regression test for a bug, adding a fake, speeding up or de-flaking a slow test, or reviewing tests in a pull request.
license: MIT (adapted from marekkirejczyk/skills refactor-tests; see LICENSE.txt)
---

# Write tests

The daemon, the CLI and the MCP server are tested in Rust; the apps and their packages in Swift. The levels and rules
below hold for both; the examples are in Swift.

**Rust.** Tests live in the crate: `src/**/tests*.rs` for what is private, `tests/*.rs` for its public surface,
listed in `tests/suite.rs` (one program per crate). Name a
test as the sentence it proves (`a_locked_phone_answers_device_locked`). Shared fakes are behind the `testing` features:
`trail_base::testing` (`FakeRuntimeClock`, `FakeIdGenerator`) and `trail_session::testing` (`FakeSessionAdapter`,
`FakeStageBarrier`, `RuntimeConformanceHarness`). Compare whole values with `assert_eq!`; a live test carries `#[ignore]`
with the reason. Run it filtered: `(cd rust && cargo test -p <crate> [--test suite] [<file>::<name>])`.

**Swift.** Tests use Swift Testing (`@Suite`, `@Test`, `#expect`, `#require`). Package tests live in
`Tests/<Area>/<Module>Tests`; shared fakes and harnesses in `Tests/Support`; the Desktop app's hosted tests in
`Apps/TrailDesktop/Tests`. Always run filtered: `timeout 900 swift test --filter '^<Module>Tests\.<Suite>'`.

## Pick the level

Fast by construction: use the **cheapest level that can prove the behavior**, and go up only for what only the
slower level proves. A test that only checks a decision does not need a daemon, a simulator or the app.

| Kind | Proves | Rules |
| --- | --- | --- |
| Pure function | codecs, parsers, presentation, layout, policies, models | [references/pure-functions.md](references/pure-functions.md) |
| Service with fakes | tools and providers over `DeviceSession` with `FakeSessionAdapter`, controllers over a fake service, MCP over a fake daemon | [references/services.md](references/services.md) |
| File round trip | stores, registries, config on disk | [references/persistence-roundtrips.md](references/persistence-roundtrips.md) |
| Daemon wire | HTTP, the `/v0/observations` WebSocket, the mirror channel, MCP stdio, against an isolated daemon | [references/daemon-wire.md](references/daemon-wire.md) |
| Real system resource | `Process`, FSEvents, sockets | [references/system-resources.md](references/system-resources.md) |
| Live device | one path per critical flow on a simulator, emulator or device; gated by environment | [references/live-devices.md](references/live-devices.md) |
| Hosted Desktop | real rendering, real accessibility tree, windows, app lifecycle | [references/desktop-hosted.md](references/desktop-hosted.md) |

Read the file for the kind you are writing and apply every rule and every case it lists.

**A decision is tested once, in the core.** Product logic lives in the daemon and is tested
there. A CLI, MCP, daemon or Desktop test that re-proves the same decision is a duplicate. Parity tests (the same
get/set on CLI, MCP and app) are not duplicates. Never resolve a duplicate by copying the logic into the side being
tested.

**Extract to test.** When a slow test only checks a decision, move the decision into a small pure function with a
domain name (`internal` + `@testable import`, never `public` just for a test) and test it there. Moving code keeps
its behavior: do it in its own step, with the tests green before and after.

**Check what already covers it.** Before writing, search for a test of the same behavior and add to the existing
test file of that code. A test that duplicates another is cost without safety.

## Assertions

- Compare the whole value: `#expect(result == expected)`. Not `Equatable`? Make it so in a test extension.
- What came back first, then each effect, one `#expect` each.
- `#require` only for a precondition that makes the rest meaningless.
- Errors: `#expect(throws: SpecificError.notFound(id)) { ... }`. Never `#expect(throws: (any Error).self)`.
- A value the test cannot know (UUID, token) is checked by shape (`wholeMatch(of:)`), never `!isEmpty`.
- No `print`: use a `Comment` or an `Attachment`.

## Time and waiting

Sleeping is the first cause of slow and flaky tests.

1. **No sleep as a wait.** Wait on the signal: an `AsyncStream` the code emits, `confirmation { }`, a continuation
   the fake resolves, a daemon observation, `FakeStageBarrier` to order stages.
2. **Time is an argument.** Code that waits takes a `RuntimeClock`; the test uses `FakeRuntimeClock` and advances it.
   Code that reads `ContinuousClock` or `Date()` directly gets the clock injected.
3. "Nothing arrives" is proved by a signal that the work finished, then checking nothing else came. Not by N ms.
   If the OS gives no signal, see [references/system-resources.md](references/system-resources.md).
4. Keep `.timeLimit(.minutes(1))` as a hang guard; do not raise it.
5. `.serialized` only for real global state (environment, fixed folder, singleton). Per-test state (own temporary
   folder, own instance) keeps tests parallel.
6. Tests never swallow errors (`try?` only in cleanup). Production code that catches best-effort logs at debug level
   with context; no silent `catch {}`.

## Speed

- **Measure, do not guess.** A test is slow when a measurement says so: `timeout 900 swift test --skip-build --filter <scope>
  --xunit-output <file>` gives the time per test; record `uptime` with it, because load changes the numbers.
  Build once (`swift build --build-tests`), then run with `--skip-build`.
- Budgets per kind are at the end of each reference file (for example 5 ms for a pure function or a service with
  fakes). A test far over its budget hides a sleep, a real subprocess, a real timeout or a heavy `init()`: find which.
- Push a slow test down to a cheaper level only when a faster test covers what it asserted. Prove it: break that
  behavior in the production code, confirm a remaining test goes red, then revert the break.
- Do not delete a test for being slow; make it faster or move what it proves.
- One SwiftPM build at a time per checkout. Hosted Desktop tests open a second app window: one at a time. Live tests
  run only with their gate variable set.

## Names and shape

- `@Suite("Subject")` per type; nested suites per method when the file has several.
- `@Test("Sentence of the example")` with a short camelCase function. Read in order, the sentences list the cases.
- Struct suites; per-test state in `init()`. No mutable `static var`.
- `@Test(arguments:)` when examples differ only in data.
- Live tests: `.enabled(if:)` on the gate variable and `.tags(.live)`; skipped, never failed, without it.

## Shared test support

The `testing` modules of `trail-base` and `trail-session` are shared by every crate. Change it only when your tests cannot
be written without it, in its own commit, and say so in the pull request. A new fake inside your own target is
always fine.

## A bug you are not fixing now

Pin today's behavior and wrap the correct expectation in `withKnownIssue("…")`; it reports when the bug goes away.
`.disabled("bug: …")` only for a test that hangs or crashes. Fixing it: load `fix-bug`.

## Verify before you push

```
- [ ] Checked the behavior is not already covered; added to the existing test file when there is one
- [ ] Cheapest level that proves it; no duplicate of a core test
- [ ] No sleep, no real clock, no shared mutable state
- [ ] Shared fakes changed only if needed, in their own commit
```

```sh
timeout 900 swift test --filter '^<Module>Tests\.<Suite>/<test>'                       # alone
timeout 900 swift test --filter '^<Module>Tests\.'                                     # the touched target, in parallel
timeout 900 swift test --filter '^<Module>Tests\.<Suite>' --maximum-repetitions 20 --repeat-until fail   # repeated
```

Do not run the whole suite by habit: run the target you touched.

## Related skills

- `fix-bug`: regression test first, proof that it fails without the fix.
- `localize-ui-text`: tests of presentation code that carries text.
