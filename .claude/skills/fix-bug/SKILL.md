---
name: fix-bug
description: Fixes a bug in the Trail repository so the fix is provable. Reproduces it first (on a simulator, emulator or device through Trail itself when the bug is on a device), finds the root cause, writes a regression test that fails without the fix, fixes it once in the shared code, and writes a pull request with the evidence. Use when asked to fix a bug, a regression, a crash, a flaky behavior or wrong output, or to prepare a bug-fix pull request.
---

# Fix a bug

A fix is done when someone who was not there can see that the bug existed, why it happened, and that it is gone.
Copy this checklist into your notes and work through it in order:

```
- [ ] 1. Reproduced, with exact steps (or reported as not reproducible)
- [ ] 2. Root cause found and stated in one or two sentences
- [ ] 3. Regression test written; it fails for the right reason
- [ ] 4. Fix applied at the cause, in the shared code
- [ ] 5. Test green; fix reverted once and the test went red again
- [ ] 6. Tests of the touched target green
- [ ] 7. Before/after evidence for anything a person sees
- [ ] 8. Pull request with problem, cause, fix, test plan and risk
```

## 1. Reproduce

- Make the bug happen before changing code. Write down the steps, the input, what happened and what you expected.
  Reading the code and concluding "this must be it" is not a reproduction.
- Reduce it: one command, one input, one screen. Drop everything that still reproduces without it.
- Bug on a device: reproduce it with Trail itself, not with ad hoc `simctl`/`adb` scripts. `trail devices list`,
  `trail snapshot`, `trail tap`, `trail logs` and `trail capture image` give steps a reviewer can repeat
  (`trail --help` lists the rest). Use a simulator or emulator unless the bug only exists on hardware.
- Cannot reproduce: stop. Say so on the issue with what you tried (version, macOS, device, steps) and ask for what
  is missing. Do not ship a guessed fix.
- Before starting, look for an open pull request that already fixes it, and for an existing test of this behavior.

## 2. Find the root cause

- Trace the wrong value back to where it is produced. Fix the cause, not the place where it shows.
- One hypothesis at a time, tested with the smallest change. A failed hypothesis is reverted before the next one.
- **Three failed fixes mean the model of the problem is wrong.** Stop, write down what you learned, and ask before
  trying a fourth.
- Red flags: "quick fix for now", a `try?` or a retry that hides the error, a sleep that "makes it pass", a fix
  only in the CLI or only in the app.

## 3. Write the regression test first

- Load the `write-tests` skill for levels and conventions. Use the fastest level that shows the bug: a pure
  function or a service with fakes before anything that needs a daemon, a simulator or the app.
- Add it to the **existing test file** of the code you fix, next to the closest cases: in the crate for the daemon, the
  CLI and the MCP server (`rust/crates/<crate>`), in `Tests/<Area>/<Module>Tests` for the apps' packages. A new file only for a new subject.
  Desktop app logic that cannot move to a package is tested in `Apps/TrailDesktop/Tests` (hosted, slower).
- Name it after the behavior, not the issue number: `a_tap_outside_the_screen_is_rejected`,
  `@Test("A tap outside the screen is rejected")`. The first
  line of the test says what it guards and links the issue: `// Regression test for <issue URL>`. Comments describe
  the behavior, never the conversation or the attempts that led to the fix.
- A hang or a slowdown is guarded by a benchmark (`rust/crates/trail-bench`), not by a test that measures time.
- Run it filtered and watch it fail **on the assertion about the bug**, not on a compile error or setup:

  ```sh
  (cd rust && cargo test -p <crate> <test name>)
  timeout 900 swift test --filter '^<Module>Tests\.<Suite>'
  ```

- No test is possible (a pure rendering defect, a timing that only real hardware shows): say why in the pull
  request and make step 7 carry the proof.

## 4. Fix

- Change the least code that removes the cause.
- Product logic lives in the daemon (`rust/crates`) and is used the same way by the CLI,
  the MCP server and the apps. Fix it there once; never patch one front end and leave the others.
- Keep the diff on the bug. Cleanups you noticed go in a separate pull request.
- A best-effort `catch` or tolerated `Err` logs at debug level with context. Swallowing it is never the fix.

## 5. Prove the test guards the fix

1. Run the new test: green.
2. Revert only the production change (keep the test), run it again: it must go red. Restore the fix.
   A test that stays green without the fix does not guard anything: rewrite it.
3. Keep the output of the failing run and the passing run.

## 6. Check nothing else broke

Run the tests of the crate or target you touched (`cargo test -p <crate>`, `--filter '^<Module>Tests\.'`). Do not run the whole suite by
habit. Touched a shared contract (MCP tools, wire types, CLI output)? Run that target's tests too. A failure there
is yours until proven otherwise: never assume it was already broken; check it on the base branch.

## 7. Evidence for what a person sees

Layout, rendering, a wrong label, an animation, a device screen: capture the same view **before** and **after**.
Window capture, not the whole screen, and no personal data in frame. Details and device tips:
[references/evidence.md](references/evidence.md). Text changed? Check every language (load `localize-ui-text`).

## 8. Pull request

Use the template in [references/pull-request.md](references/pull-request.md): the behavior a person sees first,
steps to reproduce, root cause, fix and why this is the right place, **test plan (what you ran, where, and the
result)**, before/after, risk. Do not list checks CI already runs, and do not narrate attempts. Link the issue it
closes. If you did not run something, say so. See CONTRIBUTING.md for the rest of the process.

Commit: `fix(<area>): <what is no longer wrong>`, body of up to three sentences: "When X happens, Y does Z. Thus, W."

## When the bug cannot be fixed now

Pin today's behavior and mark the correct one as a known issue, so the suite tells you when it changes (in Rust, a test
of the correct behavior with `#[ignore = "bug: …"]` beside the one that pins today's):

```swift
@Test("A negative duration (bug: should be rejected)")
func negativeDuration() {
    withKnownIssue("parseDuration accepts negative values") {
        #expect(throws: DurationError.negative) { try parseDuration("-5s") }
    }
}
```

Open an issue with the reproduction and link it from the test.

## Flaky bugs

A test that fails only sometimes is a bug with a timing cause. Reproduce it with repetition
(`timeout 900 swift test --filter <test> --maximum-repetitions 50 --repeat-until fail`), find the race, and fix it by waiting on
a signal. Never by adding a sleep, a retry or `.serialized`.

## Verify before you hand it over

```sh
timeout 900 swift test --filter '^<Module>Tests\.<Suite>/<test>'   # green with the fix, red without it
timeout 900 swift test --filter '^<Module>Tests\.'                  # the touched target
```

## Related skills

- `write-tests`: levels, fakes, waiting on signals, naming.
- `localize-ui-text`: when the fix changes visible text.
