# Bug-fix pull request

Title: `fix(<area>): <what is no longer wrong>` (for example `fix(runtime): reject taps outside the screen`).

```markdown
Fixes #<issue>

## Problem
What a person saw, and what they expected.

## Steps to reproduce
1. ...
2. ...

## Root cause
One or two sentences: why it happened.

## Fix
What changed and why this is the right place. One line on an alternative only if a reviewer would ask.

## Test plan
- Regression test: `<Module>Tests.<Suite>/<test>`, red before the fix and after reverting it, green with it.
  (paste the two short outputs)
- Target tests: `cargo test -p <crate>` or `swift test --filter '^<Module>Tests\.'`: <N> tests passed.
- Manual check: <device or simulator, OS version>, <steps>, <result>. Or: "not run, because ...".

## Before / after
<images or recording, for visual bugs>

## Risk
What else could be affected and what you ran to check it.
```

Do not list checks CI already runs. Do not narrate the attempts that led to the fix.
