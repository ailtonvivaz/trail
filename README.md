# Trail

[![Latest release](https://img.shields.io/github/v/release/ailtonvivaz/trail)](https://github.com/ailtonvivaz/trail/releases/latest)
[![License: Apache 2.0](https://img.shields.io/badge/license-Apache%202.0-blue)](LICENSE)
[![macOS 26.3+, Apple silicon](https://img.shields.io/badge/macOS-26.3%2B%20%C2%B7%20Apple%20silicon-black)](https://gettrail.dev)
[![Trail Remote on TestFlight](https://img.shields.io/badge/Trail%20Remote-TestFlight-blue)](https://testflight.apple.com/join/d6vz8WXF)
[![Trail MCP server on Glama](https://glama.ai/mcp/servers/ailtonvivaz/trail/badges/score.svg)](https://glama.ai/mcp/servers/ailtonvivaz/trail)

Trail runs, inspects and automates iOS and Android devices (simulators, emulators and physical devices) from a Mac, and everything the app does is also available to AI agents through the CLI and an MCP server.

[Website](https://gettrail.dev)

<img src="docs/assets/hero.webp" alt="Trail for Mac: the device sidebar, an iPhone 17 Pro simulator running Bean, a sample coffee app, and the Elements inspector showing the live accessibility tree." width="1280">

[English](README.md) | [Português (Brasil)](README.pt-BR.md) | [简体中文](README.zh-CN.md)

## Install

Trail Desktop (the Mac app, with the `trail` command line tool and MCP server inside):

```sh
brew install --cask ailtonvivaz/tap/trail
```

Or download [Trail.dmg](https://github.com/ailtonvivaz/trail/releases/latest/download/Trail.dmg) and drag Trail to Applications.

Get [Trail Remote for iPhone and iPad on TestFlight](https://testflight.apple.com/join/d6vz8WXF). It requires iOS or iPadOS 26 or later.

<!-- screenshot: docs/assets/remote.webp — pending -->

### Let your agent set it up

Paste this into Claude Code or Codex. The [installation guide](https://gettrail.dev/install.md) walks the agent through installing and configuring Trail:

```text
Install Trail on this Mac and connect it to yourself. Follow https://gettrail.dev/install.md
```

## Requirements

- A Mac with Apple Silicon and macOS 26.3 or later.
- Xcode for iOS Simulator work; the Android SDK for Android emulators and devices.
- Trail Remote: iOS or iPadOS 26.0 or later.
- Physical iPhone and iPad: iOS 17 or later (tested on iOS 26 and 27). Wi-Fi after cable pairing has been validated on iOS 27.
- Physical Android devices: Android 8.0 (API 26) or later, over USB or wireless debugging.
- Full VoiceOver control on physical Apple devices requires iOS 27 or later.
- Install `.app`, `.ipa` and `.apk` files. Android App Bundles (`.aab`) are not supported.

Homebrew checks the major macOS version only: it may install Trail on 26.0–26.2, but the app requires **macOS 26.3 or later**.

## Connect an agent

On first launch, Trail Desktop’s onboarding connects Claude Code or Codex from the Agents page. To register the MCP server and install the Trail skills, run the following commands.

```sh
trail integrations connect claude-code
trail integrations install-skill claude-code
```

Replace `claude-code` with `codex` for Codex. For other MCP clients, register `trail mcp` as a local stdio server.

The [product skills](skills/) each include a `SKILL.md` and a `references/` folder.
The installer adds `trail` for everyday navigation and six skills you can use independently.
Choose `trail-testing` for interactive regression checks, `trail-scenarios` for Scenario files,
`trail-accessibility` for screen reader journeys, `trail-debugging` for logs and network failures,
`trail-evidence` for screenshots and video, or `trail-simulation` for device conditions.
Read the same guides with `trail guide` or open `skill://trail/SKILL.md` in an MCP client.

Run `trail integrations status` to check the installation. Repeat `install-skill` to update the set.
For example, `trail integrations install-skill codex --remove` removes the set from Codex.
The Trail skills belong to Trail: `install-skill` and Trail Desktop replace them with this version, edits
included, and Trail Desktop updates them by itself for an agent connected to it. To add your own, make a skill
beside them. A folder or link Trail didn’t create at one of their names is never touched; `--force` deletes it
and installs, with no backup. Installing skills leaves MCP toolsets unchanged.

## Use it

```sh
trail devices list
trail app launch com.example.app
trail snapshot
trail tap "Sign in" --completion change
trail wait element appears "Welcome"
trail screen image screen.png
```

With one device running, Trail remembers its ID for this session while the daemon runs. With several, set
`export TRAIL_DEVICE=ios` in one shell and `export TRAIL_DEVICE=android` in another if each platform has one
running device. For automation, use canonical IDs from `trail devices list`. Pass `--device` for a single
command. If the default goes offline, reconnect it or choose another device explicitly.

A launcher that starts a fresh CLI process for each step can pass the same `TRAIL_SESSION_ID` to every step
of one task (1–64 ASCII letters, digits, dots, underscores or hyphens). Use a different ID for each task.
Each MCP server has its own session. Start it with `TRAIL_DEVICE` or pass `deviceId` per call.

`trail app select com.example.app` selects an app without opening it. Launch and activate also select it. A launch from the CLI or MCP selects the app in Trail Desktop too; select and activate do not.
`snapshot` follows focus. Element actions, scrolling and waits expect the selected app in focus, or use the
focused app if none is selected. After switching apps, read the screen and use `--app` for one step or
select the new app. Use `trail app context` to check both focus and selection.

Run `trail --help` or `trail <command> --help` for the rest.

## Build from source

You need Xcode 27 (macOS 27 SDK) and [XcodeGen](https://github.com/yonaskolb/XcodeGen). The app runs on macOS 26.3 or later.

```sh
swift build                                    # library targets
swift build --package-path Executables         # trail and traild
Apps/TrailDesktop/Scripts/generate-project.sh  # then open Apps/TrailDesktop/TrailDesktop.xcodeproj
Apps/TrailRemote/Scripts/generate-project.sh
```

The repository carries no Apple team. Mac Debug and iOS Simulator builds work as they are; running on a physical iPhone needs your own team. See [Apps/Signing.xcconfig](Apps/Signing.xcconfig).

## Privacy

Trail has no in-app analytics. It checks for updates on GitHub through Sparkle.

## Project status

Trail is at 0.x and changes quickly. Command names, MCP tools, protocol contracts and file formats may change between releases; every such change is listed under "Breaking changes" in the release notes. It is usable today for driving simulators, emulators and devices from agents and scripts. If you automate against it, pin a version.

## Contributing

- Working with a coding agent is recommended: [AGENTS.md](AGENTS.md) and the skills in `.claude/skills` guide it.
- Bug reports and bug-fix pull requests are welcome, with a test that fails before the fix and passes after.
- For a feature, open a proposal first; once it is accepted, anyone can send the pull request.
- Translations, including new languages, are welcome as pull requests.
- Read [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request.

## License

Trail is licensed under the Apache License 2.0. See [LICENSE](LICENSE).
