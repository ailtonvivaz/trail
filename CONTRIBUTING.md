# Contributing to Trail

Thanks for helping. Trail runs, inspects and automates iOS and Android devices from a Mac, for people and for agents.
Contributions of every size are welcome: bug reports, fixes, tests, docs, translations and features.

Start with [AGENTS.md](AGENTS.md). It has the layout, the build commands and the rules every change follows, and it is
the same guide your coding agent reads.

## Use an agent

Trail is built and maintained with coding agents, and we recommend you work the same way. The repository is set up
for it:

- [AGENTS.md](AGENTS.md) (also `CLAUDE.md`) gives the agent the layout, commands and rules.
- Project skills in `.claude/skills` (also `.agents/skills`) walk through the common tasks:
  - `fix-bug`: reproduce, find the root cause, regression test first, fix, prove it.
  - `write-tests`: test levels, fakes, waiting on signals, naming.
  - `localize-ui-text`: any user-visible text or translation.
  - `create-trail-icon`: draw and preview an icon for the apps.
  - `add-feature`: a feature end to end, the same in the apps, the CLI and the MCP server.
  - `verify-on-device`: your own build of Trail driving a simulator or emulator, with evidence.

You own what you submit, however it was written. Before you open a pull request, make sure that:

- you read and understand every line of the diff and can answer questions about it;
- you ran it: the tests of the targets you touched pass, and for behavior on a device, you saw it work;
- the description matches what the change really does.

Bulk pull requests that nobody reviewed before sending (mass renames, generated refactors, "fixes" without a
reproduction) are closed.

## Report a bug

Open a [bug report](https://github.com/ailtonvivaz/trail/issues/new?template=bug.yml) with the steps to reproduce,
what you expected, what happened, and your Trail, macOS and device versions. `trail diagnostics export` collects logs
you can attach. Security problems never go in an issue: see [SECURITY.md](SECURITY.md).

## Claim an issue

You can send a fix without opening an issue or using the bot. If you'd like to reserve work, pick an open issue
with the `bug`, `accepted` or `help wanted` label. The repository owner can also take an untriaged issue.
Choose an unlocked issue with no assignee or `in progress` label and a blank, **Backlog** or **Todo** status.
The bot ignores edits, pull request comments and issues marked `invalid`, `duplicate` or `wontfix`.

1. Post a new comment containing only `/claim` on the issue. Wait for the bot to confirm your reservation.
   It assigns you, adds `in progress` and sets the issue status to **In progress**. Only one person can claim
   an issue at a time. Repeating the command won't give you a second reservation.
2. Post a progress update on the issue at least once a week. After seven days without a comment from you,
   the bot gives you 48 hours to respond before releasing the issue. An open pull request linked as described
   below keeps your claim active. Maintainers manage manual assignments separately.
3. To give up your claim, comment `/unclaim` on the issue. Only the person who claimed it can do this.
   Maintainers can change assignees directly on GitHub. A release removes the assignment and the
   `in progress` label and returns the issue to **Backlog** or **Todo**.

Open your pull request against `main` and put `Fixes #123` in its description, replacing 123 with the issue
number. GitHub links the work and closes the issue on merge. While your closing pull request is open, the issue
shows **In review**. Closing it without merging or removing the link returns the issue to **In progress** once
your last linked pull request is gone. Use `Refs #123` for partial work. A reference or another contributor's
pull request leaves your claim alone. Closing your linked pull request starts a fresh week for updates.
When GitHub closes an issue as completed, the bot removes `in progress` and marks the issue **Done**.
Reopening it restores a confirmed claim if the assignment is unchanged.

## Fix a bug

Bug fixes don't need an issue first, though linking one helps. A fix includes:

- the steps to reproduce the problem;
- a regression test that fails before your change and passes after it;
- the root cause in one or two sentences, fixed where it starts (shared logic lives in the
  daemon, `rust/crates`, never in one client only);
- a before and after capture for anything a person sees.

The `fix-bug` skill is that workflow step by step.

## Propose a feature

Propose before you code. Open a
[feature request](https://github.com/ailtonvivaz/trail/issues/new?template=feature.yml) that describes:

- the problem, and who runs into it;
- the evidence: a workflow that breaks today, logs, devices, how often it happens;
- what it adds to Trail, and the alternatives you considered.

The discussion happens in the open, on the issue. When it fits the product, the issue gets the `accepted` label and
anyone can send the pull request, you included. Issues labeled `help wanted` are accepted and looking for someone to
take them.

A feature pull request without an accepted proposal is closed with a pointer to open one. It is not a judgment of the
work; it saves you from building something that might not land. Ideas that ship are credited in the release notes.

A feature usually touches more than one layer. Keep in mind:

- **CLI, MCP and the apps stay in step.** Anything the UI reads or changes, the CLI and the MCP server can too, in the
  same change, with the same logic underneath.
- **Use the existing UI components.** No new visual styles; if a component lacks a variant, extend it.
- **Only permissive licenses inside Trail** (MIT, Apache 2.0, BSD…): nothing copied, linked or bundled may be GPL, AGPL,
  LGPL or non-commercial. An optional separate program may have any license: the user installs it from its official
  source after seeing and accepting its license, and Trail only runs it or talks to it.

## Translations

Corrections to any language and new languages are welcome as pull requests.

- Work through the `localize-ui-text` skill and `scripts/xcstrings.py`; don't edit `.xcstrings` files by hand.
- Use the wording the platform already uses in that language (Apple's terms on Apple platforms).
- A new language covers every string of the catalog it adds to.
- `python3 scripts/xcstrings.py check <catalog>` and `python3 scripts/xcstrings.py roundtrip <catalog>` must pass.

## Before you open a pull request

- For standalone Swift builds and tests, run `scripts/build-icons.sh` after cloning and when the Rust icon generator
  changes. The Xcode project generation scripts already do this.
- Run the tests of the targets you touched, not the whole suite, for example
  `(cd rust && cargo test -p trail-session)` or `timeout 900 swift test --filter TrailClientTests`.
- Keep the change on one subject. Cleanups you noticed go in a separate pull request.
- Write commits as `type(area): what changes` (`fix(android): …`, `feat(cli): …`), with a short body that says why.
- Fill in the pull request template: what, why, how you tested it, and evidence.

Small, focused pull requests are reviewed fastest. If a review takes a while, a friendly ping on the pull request is
fine.

## Versions

Trail follows semantic versioning. While the version starts with `0.`:

- **Minor** (`0.2.0`): a change that breaks a contract someone relies on: a CLI command, flag or JSON output, an MCP
  tool or its parameters, the daemon's HTTP or WebSocket protocol, or a file format.
- **Patch** (`0.1.1`): everything else: fixes, new commands and tools that add without breaking, the apps' UI.

Release notes list breaking changes under their own heading. The version lives in the `VERSION` file.

## License

Trail is licensed under the [Apache License 2.0](LICENSE). By contributing, you agree that your contribution is
licensed under the same terms (section 5 of the license). There is no separate agreement to sign.

## Code of conduct

Everyone taking part follows the [Code of Conduct](CODE_OF_CONDUCT.md).
