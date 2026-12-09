# Real system resources

Tests that use a real macOS resource that no fake proves: `Process`/`Subprocess` (exit, signal, pipe),
FSEvents/`DispatchSource` (`FileTreeWatcher`), local sockets, `ProcessExitWatcher`, Keychain, `xcrun`
without a device. It does not start a simulator/emulator (that is `live-devices.md`).

These are the tests most prone to flakiness: the OS delivers events with variable delay and a developer
machine often runs several jobs at once. That is why this level exists only for what **only the OS
proves**.

## Rules

1. **Only the contract with the OS.** What stays here: "the event arrives", "the process exited with code
   X", "the pipe closes". The decision about the event (filtering an ignored path, coalescing, classifying
   an exit code) moves down to a pure function or a service with a fake event source.
2. **Wait by signal, with a ceiling.** Wait for the event on a stream/continuation with
   `.timeLimit(.minutes(1))` as a safety net. Never `Task.sleep` before reading.
3. **Negative proof has a measured minimum window.** When you must prove "does not signal" and the OS gives
   no marker, use a short, explicit window (a named constant with a comment saying where the measurement
   came from), and preferably a marker: trigger an event that **must** signal after the one that must not,
   and check that the first signal received is the marker's.
4. **OS latency goes in setup, not in a sleep.** "Letting the creation event pass" is done by waiting for
   that event (or opening the stream with `since: now` when the API allows), not with a fixed 500 ms.
5. **Own resources.** Temporary folder, ephemeral port, child process per test; `defer` cleans up;
   nothing global — so `.serialized` is not needed.
6. **Child process always reaped, without blocking the pool.** Every child ends and is reaped on every path
   (`closingOnExit`), exactly once (reaping an already-reaped pid again can kill another process that
   reused it). In an `async` test, never `Process.waitUntilExit()` (it blocks a cooperative thread and
   `.timeLimit` cannot cut it): wait for the end with `terminationHandler`/a continuation, or `waitpid` on
   a `DispatchQueue`. **A child observed by `ProcessExitWatcher`/a process `DispatchSource` cannot be a
   Foundation `Process`**: if the source handles the exit first, `waitUntilExit` never returns. Use
   `posix_spawn` with `POSIX_SPAWN_SETSIGDEF` + an empty mask (otherwise the child inherits an ignored
   SIGTERM and does not exit) and reap with `waitpid` (see `ProcessExitWatcherTests`).
7. **Platform gate.** `#if canImport(...)` or `.enabled(if:)` for what exists only on macOS; never fail on
   Linux because of a missing resource.

## Cases

- The event arrives, once per kind of event the code consumes.
- The resource disappears/fails (process dies, folder removed, port in use) and what the code does (typed
  error + log).
- Cancellation releases the resource (stream ended, process reaped, observer removed).

## Speed

**Budget: 100 ms per test, apart from the justified negative window.** Common causes: "settling" sleeps
(the biggest cost at this level in Trail: 300–500 ms per test), a real process where a fake fit, generous
timeouts used as waits.

## Names

`@Suite("<Resource>")`; `@Test` states the contract: `"A file added in the folder signals"`, `"A child that
exits with 3 reports 3"`.
