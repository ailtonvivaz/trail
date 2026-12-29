<h1 align="center">
  <a href="https://gettrail.dev"><img src="docs/assets/banner.webp" alt="Trail. Test iOS and Android apps on your Mac. By hand, or with your AI agent. An agent is using an iPhone, and a person is tapping on a Pixel." width="1000"></a>
</h1>

<p align="center">
  <a href="https://github.com/ailtonvivaz/trail/releases/latest"><img src="https://img.shields.io/github/v/release/ailtonvivaz/trail" alt="Latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache%202.0-blue" alt="License: Apache 2.0"></a>
  <a href="#requirements"><img src="https://img.shields.io/badge/macOS-26.3%2B%20%C2%B7%20Apple%20silicon-black" alt="macOS 26.3 or later, Apple silicon"></a>
</p>

<p align="center">
  <a href="#quick-start">Quick start</a> ·
  <a href="#features">Features</a> ·
  <a href="#what-works-on-each-device">What works on each device</a> ·
  <a href="#connect-an-agent">Connect an agent</a> ·
  <a href="#use-the-command-line">Command line</a> ·
  <a href="https://gettrail.dev">Website</a>
</p>

<p align="center">
  <b>English</b> · <a href="README.pt-BR.md">Português (Brasil)</a> · <a href="README.zh-CN.md">简体中文</a>
</p>

**Simulators, emulators and real phones in one Mac app, with logs, crashes and performance beside them.** You and your agent work on the same device, in the same window. Watch every tap, take over with one click, and keep the test it wrote: it runs again without AI.

Agents connect over MCP or use the `trail` command. Free and open source, no account.

## Quick start

### macOS

```sh
brew install --cask ailtonvivaz/tap/trail
```

Or download [Trail.dmg](https://github.com/ailtonvivaz/trail/releases/latest/download/Trail.dmg) and drag Trail to Applications. The app comes with the `trail` command and the MCP server.

Or paste this into Claude Code or Codex, and it [installs Trail](https://gettrail.dev/install.md) and connects itself:

```text
Install Trail on this Mac and connect it to yourself. Follow https://gettrail.dev/install.md
```

### Linux and Windows

The `trail` command and the MCP server run on Linux x86_64 and Windows x64, without the app. They work with Android emulators and phones, and with a real iPhone or iPad. Run `trail web start` to see the device in your browser. iOS simulators and Trail Desktop need a Mac. This version is newer and less tested, and the Windows programs are not signed yet, so Windows may show a warning.

```sh
curl -fsSL https://gettrail.dev/install.sh | sh
```

```powershell
irm https://gettrail.dev/install.ps1 | iex
```

<details>
<summary>Installation details</summary>

The short URLs redirect to the installers on GitHub Releases. These commands run a script with your account’s permissions. To review it first, download the script from a specific release. For an [immutable release](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases), verify the local copy with `gh release verify-asset vX.Y.Z install.sh -R ailtonvivaz/trail` (use `install.ps1` on Windows). Replace `X.Y.Z` with the version you chose. Run the verified copy with `TRAIL_VERSION` set to that version. `latest` can change.

**Linux x86_64** requires `curl`, `tar`, `sha256sum` and `flock`. [install.sh](scripts/install.sh) installs the CLI and MCP server in `~/.local/lib/trail`. It links `~/.local/bin/trail` when the name is free and leaves your shell profile unchanged.

**Windows x64** uses PowerShell. [install.ps1](scripts/install.ps1) installs the CLI and MCP server in `%LOCALAPPDATA%\Programs\Trail`. It appends the folder to your user PATH if no other command takes precedence. Set `$env:TRAIL_NO_MODIFY_PATH = '1'` first to skip the permanent PATH change.

The installer downloads the package and SHA-256 checksum from the same tag. That check detects corruption. To check against a digest you trust independently, set `TRAIL_ARCHIVE_SHA256` to the 64 hexadecimal digits for the package. This checks the archive only. Verify the script before running it.

Run `trail doctor` to check your setup. If another command already exists, use the full path the installer prints. `trail cli status` shows the installations, the command on PATH and its target. `trail integrations status` shows which command your agents use.

To remove terminal access on Linux, run `trail cli remove` from that installation. On Windows, run the saved script with `.\install.ps1 -Remove`. It removes only the PATH entry it added. A component that still needs Trail keeps the runtime. To reclaim disk space, first check your agent registrations, finish active work, run `trail daemon stop` and delete the installation folder only if no other component uses it. Your data folder is separate.

</details>

### Updates

Run `trail update` to check for a new version. Trail Desktop uses Sparkle for automatic updates according to your settings, whether installed from the DMG or Homebrew. If the command reports `app`, `trail update --confirm` asks Trail Desktop to install the update. For `homebrew` or `standalone`, it only prints instructions.

On Linux and Windows, rerun the installer to update or repair the CLI. It prepares a complete version before switching and keeps earlier files for running processes. A busy daemon can keep serving compatible clients. If Trail asks you to stop an older daemon, finish your work first.

Opening Trail Desktop preserves existing commands and agent registrations. The Mac app includes its own command. If the DMG and Homebrew point to the same app, it appears once. To change which installation an agent uses, run `trail integrations connect codex` from the copy you want. Edit custom settings in the agent itself.

## Features

<img src="docs/assets/window.webp" alt="Trail Desktop with an iPhone 17 Pro simulator running a sample coffee shop app. Claude Code is using the device, a Take Over button sits under the phone, and the Network panel lists each request." width="1000">

- **Inspect:** network calls, logs, crashes, performance, elements and saved app data, live beside the device.
- **Automate:** your agent and your scripts tap by name, not by coordinates, and every tap returns what changed on the screen.
- **Listen:** [read what VoiceOver and TalkBack say](#read-what-voiceover-and-talkback-say), as text.
- **Test:** [save a flow in a short file](#let-ai-write-the-test-run-it-without-ai) and run it again with no AI involved.
- **Simulate:** location and trips along real streets, camera, microphone, a bad signal, permissions, language, text size and deep links.
- **Record:** screenshots and videos in the device frame, with what the screen reader said as captions.
- **Share:** your agent gets the same controls you have, and Trail shows when it is using the device.
- **Leave the desk:** Trail Mobile shows your Mac’s devices on your iPhone or iPad, over your own network. [Join the beta on TestFlight](https://testflight.apple.com/join/d6vz8WXF).

## What works on each device

Simulators and emulators cover every row, with the limits in the notes. Real phones cover most.

| | iOS Simulator | iPhone and iPad | Android Emulator | Android phone |
| --- | :---: | :---: | :---: | :---: |
| See the screen and use it | ✅ | ✅ | ✅ | ✅ |
| Screenshots and video | ✅ | ✅ | ✅ | ✅ |
| Saved tests | ✅ | ✅ | ✅ | ✅ |
| Elements | ✅ | ✅ | ✅ | ✅ |
| Logs, crashes and performance | ✅ | ✅ | ✅ | ✅ |
| What the screen reader says | ✅ | ✅ | ✅ | ✅ |
| Network calls | ✅ | 🟡 ¹ | ✅ ² | 🟡 ¹ |
| Saved app data | ✅ | – | ✅ ³ | ✅ ³ |
| Location, deep links and text size | ✅ | ✅ | ✅ | ✅ |
| Language | ✅ | ✅ | ✅ | ✅ |
| Permissions | ✅ | – | ✅ | ✅ |
| Face ID and fingerprint | ✅ | – | ✅ | – |
| Fake camera and microphone | ✅ | – | ✅ | – |
| Slow or lost connection | ✅ | – | ✅ | – |

¹ Partial: React Native debug builds connected to Metro. [Native debug builds are planned](https://github.com/ailtonvivaz/trail/issues/110). ² HTTPS needs a system image without Google Play. ³ Debuggable builds.

## Read what VoiceOver and TalkBack say

Trail turns the screen reader on and writes down every word it says. This heart looks fine in a screenshot. VoiceOver just calls it “Button”.

<table align="center">
  <tr><th width="50%">VoiceOver</th><th width="50%">TalkBack</th></tr>
  <tr><td colspan="2" align="center"><img src="docs/assets/readers.webp" alt="The same screen on an iPhone and a Pixel. The screen reader’s focus is on a heart button in the top corner." width="560"></td></tr>
  <tr><td align="center">Menu, Back button</td><td align="center">Navigate up, Button</td></tr>
  <tr><td align="center"><b>Button</b></td><td align="center"><b>Unlabelled, Button</b></td></tr>
  <tr><td align="center">Flat White</td><td align="center">Flat White</td></tr>
</table>

## Let AI write the test. Run it without AI.

Your agent saves the steps and the checks in a short file you can read. Run it from the app or the terminal as often as you like. If a check fails, the command fails too.

```yaml
name: Two flat whites
app: com.trail.demo.bean
steps:
  - launch_app
  - tap: { query: { accessibilityIdentifier: drink-flat-white } }
  - tap: { query: { accessibilityIdentifier: add-to-cart } }
  - tap: { query: { accessibilityIdentifier: add-to-cart } }
  - tap: { query: { label: Cart, role: tab } }
  - assert_element: { query: { label: "Total, $9.00" }, until: appears }
```

```sh
trail scenario run two-flat-whites.trail
```

## Connect an agent

Trail Desktop offers to connect Claude Code or Codex the first time you open it. To do it from the terminal:

```sh
trail integrations connect claude-code        # or codex
trail integrations install-skill claude-code
```

For any other MCP client, register `trail mcp` as a local stdio server. The [Trail skills](skills/) teach the agent how to drive a device; [updating and removing them](docs/command-line.md#agent-skills) takes one command.

Then ask for something you can watch:

> Add two drinks to the cart on the iPhone simulator, check the total and show me the network calls.

> Turn on VoiceOver and tell me which buttons on this screen have no name.

> Save what you just did as a Trail scenario, so I can run it again.

[![Trail MCP server on Glama](https://glama.ai/mcp/servers/ailtonvivaz/trail/badges/score.svg)](https://glama.ai/mcp/servers/ailtonvivaz/trail)

## Use the command line

```sh
trail devices list
trail app launch com.example.app
trail snapshot
trail tap "Sign in" --completion change
trail wait element appears "Welcome"
trail screen image screen.png
```

With one device running, you don’t have to name it. With several, or in a script, see [choosing the device and the app](docs/command-line.md). Run `trail --help` or `trail <command> --help` for the rest, and `trail guide` to read the guides your agent reads.

## Requirements

- Linux x86_64 or Windows x64 for the `trail` command and the MCP server. `trail doctor` tells you what is missing.
- Trail Desktop requires a Mac with Apple Silicon and macOS 26.3 or later.
- Xcode for iOS Simulator work; the Android SDK for Android emulators and devices.
- Trail Mobile: iOS or iPadOS 26 or later.
- Physical iPhone and iPad: iOS 17 or later (tested on iOS 26 and 27). Wi-Fi after cable pairing has been validated on iOS 27.
- Physical Android devices: Android 8.0 (API 26) or later, over USB or wireless debugging.
- Full VoiceOver control on physical Apple devices requires iOS 27 or later.
- Install `.app`, `.ipa` and `.apk` files. Android App Bundles (`.aab`) are not supported.

Homebrew checks the major macOS version only: it may install Trail on 26.0–26.2, but the app requires **macOS 26.3 or later**.

## Build from source

You need Xcode 27 (macOS 27 SDK), [Rust](https://rustup.rs) and [XcodeGen](https://github.com/yonaskolb/XcodeGen). The app runs on macOS 26.3 or later.

```sh
scripts/build-rust.sh                          # trail and traild, in rust/target/debug
Apps/TrailDesktop/Scripts/generate-project.sh  # then open Apps/TrailDesktop/TrailDesktop.xcodeproj
Apps/TrailMobile/Scripts/generate-project.sh
```

The repository carries no Apple team. Mac Debug and iOS Simulator builds work as they are; running on a physical iPhone needs your own team. See [Apps/Signing.xcconfig](Apps/Signing.xcconfig).

## Privacy

Trail needs no account and has no in-app analytics. Trail Desktop checks for updates on GitHub through Sparkle.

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
