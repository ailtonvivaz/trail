<h1 align="center">
  <a href="https://gettrail.dev/zh/"><img src="docs/assets/zh/banner.webp" alt="Trail。在 Mac 上测试 iOS 和 Android 应用。自己动手，或交给你的 AI 智能体。智能体正在使用一台 iPhone，另一个人正在点按 Pixel。" width="1000"></a>
</h1>

<p align="center">
  <a href="https://github.com/ailtonvivaz/trail/releases/latest"><img src="https://img.shields.io/github/v/release/ailtonvivaz/trail" alt="最新版本"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache%202.0-blue" alt="许可证：Apache 2.0"></a>
  <a href="#系统要求"><img src="https://img.shields.io/badge/macOS-26.3%2B%20%C2%B7%20Apple%20silicon-black" alt="macOS 26.3 或更高版本，Apple 芯片"></a>
</p>

<p align="center">
  <a href="#快速开始">快速开始</a> ·
  <a href="#功能">功能</a> ·
  <a href="#各设备支持的功能">各设备支持的功能</a> ·
  <a href="#连接智能体">连接智能体</a> ·
  <a href="#使用命令行">命令行</a> ·
  <a href="https://gettrail.dev/zh/">网站</a>
</p>

<p align="center">
  <a href="README.md">English</a> · <a href="README.pt-BR.md">Português (Brasil)</a> · <b>简体中文</b>
</p>

**iOS 模拟器、Android 模拟器和真机都在一个 Mac 应用里，日志、崩溃和性能信息就在旁边**。你和智能体在同一个窗口里使用同一台设备。每次点按你都能看到，点一下就能接管，它写的测试也会留下来：再次运行时不需要 AI。

智能体通过 MCP 连接，或使用 `trail` 命令。免费开源，无需账号。

## 快速开始

### macOS

```sh
brew install --cask ailtonvivaz/tap/trail
```

也可以下载 [Trail.dmg](https://github.com/ailtonvivaz/trail/releases/latest/download/Trail.dmg)，把 Trail 拖到“应用程序”。应用自带 `trail` 命令和 MCP 服务器。

或者把这段话粘贴到 Claude Code 或 Codex，它会[安装 Trail](https://gettrail.dev/install.md) 并自行连接：

```text
在这台 Mac 上安装 Trail，并把它连接到你自己。按照 https://gettrail.dev/install.md 操作。
```

### Linux 和 Windows

`trail` 命令和 MCP 服务器可在 Linux x86_64 和 Windows x64 上运行，不含桌面应用。支持 Android 模拟器和手机，也支持真实的 iPhone 和 iPad。运行 `trail web start` 可在浏览器中查看设备。iOS 模拟器和 Trail Desktop 需要 Mac。这个版本较新，测试也较少；Windows 程序尚未签名，因此 Windows 可能会显示警告。

```sh
curl -fsSL https://gettrail.dev/install.sh | sh
```

```powershell
irm https://gettrail.dev/install.ps1 | iex
```

<details>
<summary>安装详情</summary>

以下短链接会重定向至 GitHub Releases 上的安装脚本。这些命令会以当前用户的权限运行脚本。如需先检查脚本，请从指定版本的发布页下载。如果该版本是[不可变版本](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases)，请运行 `gh release verify-asset vX.Y.Z install.sh -R ailtonvivaz/trail` 验证本地副本（在 Windows 上使用 `install.ps1`）。将 `X.Y.Z` 替换为所选版本号。将 `TRAIL_VERSION` 设为该版本号后，再运行已验证的副本。`latest` 所指的版本可能会变。

**Linux x86_64** 需要 `curl`、`tar`、`sha256sum` 和 `flock`。[install.sh](scripts/install.sh) 会将 CLI 和 MCP 服务器安装到 `~/.local/lib/trail`，并在命令名未被占用时创建符号链接 `~/.local/bin/trail`。它不会修改 shell 配置文件。

**Windows x64** 使用 PowerShell。[install.ps1](scripts/install.ps1) 会将 CLI 和 MCP 服务器安装到 `%LOCALAPPDATA%\Programs\Trail`。如果没有其他同名命令优先执行，安装脚本会将此目录追加到用户 PATH 的末尾。如需保留原有的用户 PATH，请在安装前设置 `$env:TRAIL_NO_MODIFY_PATH = '1'`。

安装脚本从同一个版本标签下载软件包和 SHA-256 校验值，用于检测文件损坏。如果你从独立的可信来源取得了软件包的校验值，可将 `TRAIL_ARCHIVE_SHA256` 设为该值的 64 位十六进制字符串。此检查仅适用于软件包。请在运行脚本前先验证脚本。

运行 `trail doctor` 检查配置。如果已有其他同名命令，请使用安装脚本显示的完整路径。`trail cli status` 会列出各个安装位置、PATH 找到的命令及其目标。`trail integrations status` 会显示智能体使用的命令。

要移除 Linux 上的终端命令，请使用对应版本运行 `trail cli remove`。在 Windows 上，运行已保存的脚本 `.\install.ps1 -Remove`。它只会移除自己添加的 PATH 条目。其他仍依赖 Trail 的组件可以继续使用共享程序。若要释放磁盘空间，请先检查智能体的注册信息，完成当前任务，再运行 `trail daemon stop`。确认没有其他组件使用该安装目录后再删除。数据保存在单独的目录中。

</details>

### 更新

运行 `trail update` 检查更新。通过 DMG 或 Homebrew 安装的 Trail Desktop 都会根据你的设置使用 Sparkle 自动更新。如果命令显示的渠道为 `app`，运行 `trail update --confirm` 会请求 Trail Desktop 安装更新。对于 `homebrew` 和 `standalone` 渠道，该命令只显示更新步骤。

在 Linux 和 Windows 上，重新运行安装脚本即可更新或修复 CLI。脚本会先准备好完整的新版本再切换，并保留旧文件供正在运行的进程使用。忙碌的守护进程可以继续为兼容的客户端提供服务。如果 Trail 提示你停止旧版守护进程，请先完成当前任务。

打开 Trail Desktop 会保留现有的 CLI 和智能体注册信息。Mac App 自带命令。如果 DMG 和 Homebrew 指向同一个 App，它只会显示一次。要切换智能体使用的版本，请通过目标版本运行 `trail integrations connect codex`。请在智能体中编辑自定义设置。

## 功能

<img src="docs/assets/zh/window.webp" alt="Trail Desktop 中的 iPhone 17 Pro 模拟器正在运行一个示例咖啡店应用。Claude Code 正在使用这台设备，手机下方有“接管”按钮，网络面板列出每个请求。" width="1000">

- **检查**：网络请求、日志、崩溃、性能、元素和应用保存的数据，实时显示在设备旁边。
- **自动化**：智能体和脚本按名称点按，不靠坐标，每次点按都会返回屏幕上的变化。
- **聆听**：以文字形式[读出 VoiceOver 和 TalkBack 说的话](#读出-voiceover-和-talkback-说的话)。
- **测试**：[把流程存进一个简短的文件](#让-ai-写测试运行时不用-ai)，再次运行时完全不需要 AI。
- **模拟**：位置和沿真实街道的行程、相机、麦克风、弱网、权限、语言、文字大小和深层链接。
- **录制**：带设备边框的截图和视频，读屏器说的话会成为字幕。
- **共用**：智能体拥有和你一样的控制，它使用设备时，Trail 会显示出来。
- **离开桌前**：Trail Mobile 通过你自己的网络，把 Mac 上的设备显示在 iPhone 或 iPad 上。[通过 TestFlight 加入测试](https://testflight.apple.com/join/d6vz8WXF)。

## 各设备支持的功能

模拟器支持下表中的全部功能（限制见表下注释），真机支持其中大部分。

| | iOS 模拟器 | iPhone 和 iPad | Android 模拟器 | Android 手机 |
| --- | :---: | :---: | :---: | :---: |
| 查看并操作屏幕 | ✅ | ✅ | ✅ | ✅ |
| 截图和视频 | ✅ | ✅ | ✅ | ✅ |
| 保存的测试 | ✅ | ✅ | ✅ | ✅ |
| 元素 | ✅ | ✅ | ✅ | ✅ |
| 日志、崩溃和性能 | ✅ | ✅ | ✅ | ✅ |
| 读屏器说的话 | ✅ | ✅ | ✅ | ✅ |
| 网络请求 | ✅ | 🟡 ¹ | ✅ ² | 🟡 ¹ |
| 应用保存的数据 | ✅ | – | ✅ ³ | ✅ ³ |
| 位置、深层链接和文字大小 | ✅ | ✅ | ✅ | ✅ |
| 语言 | ✅ | ✅ | ✅ | ✅ |
| 权限 | ✅ | – | ✅ | ✅ |
| 面容 ID 和指纹 | ✅ | – | ✅ | – |
| 模拟相机和麦克风 | ✅ | – | ✅ | – |
| 弱网或断网 | ✅ | – | ✅ | – |

¹ 部分支持：连接到 Metro 的 React Native 调试构建。[原生调试构建已在计划中](https://github.com/ailtonvivaz/trail/issues/110)。² 读取 HTTPS 需要不含 Google Play 的系统映像。³ 可调试的构建。

## 读出 VoiceOver 和 TalkBack 说的话

Trail 会打开读屏器，并记下它说的每个字。这个爱心在截图里看不出问题，VoiceOver 却只念“按钮”。

<table align="center">
  <tr><th width="50%">VoiceOver</th><th width="50%">TalkBack</th></tr>
  <tr><td colspan="2" align="center"><img src="docs/assets/zh/readers.webp" alt="iPhone 和 Pixel 上的同一个页面。读屏器的焦点在顶部角落的爱心按钮上。" width="560"></td></tr>
  <tr><td align="center">菜单，返回按钮</td><td align="center">转到上一层级，按钮</td></tr>
  <tr><td align="center"><b>按钮</b></td><td align="center"><b>未加标签，按钮</b></td></tr>
  <tr><td align="center">澳白</td><td align="center">澳白</td></tr>
</table>

## 让 AI 写测试，运行时不用 AI

智能体把步骤和检查存进一个简短易读的文件。你可以在应用或终端里反复运行。检查失败时，命令也会返回失败。

```yaml
name: 两杯澳白
app: com.trail.demo.bean
steps:
  - launch_app
  - tap: { query: { accessibilityIdentifier: drink-flat-white } }
  - tap: { query: { accessibilityIdentifier: add-to-cart } }
  - tap: { query: { accessibilityIdentifier: add-to-cart } }
  - tap: { query: { label: 购物袋, role: tab } }
  - assert_element: { query: { label: "合计，¥36" }, until: appears }
```

```sh
trail scenario run two-flat-whites.trail
```

## 连接智能体

首次打开 Trail Desktop 时，它会提议连接 Claude Code 或 Codex。也可以在终端里连接：

```sh
trail integrations connect claude-code        # 或 codex
trail integrations install-skill claude-code
```

其他 MCP 客户端可将 `trail mcp` 注册为本地 stdio 服务器。[Trail 技能](skills/)会教智能体如何操作设备；[更新或移除技能](docs/command-line.md#agent-skills)（英文）只需一条命令。

然后让它做点你能看到的事：

> 在 iPhone 模拟器上往购物袋里加两杯饮品，检查合计，并给我看网络请求。

> 打开 VoiceOver，告诉我这个页面上哪些按钮没有名称。

> 把你刚才的操作存成 Trail 场景，方便我再次运行。

[![Glama 上的 Trail MCP 服务器](https://glama.ai/mcp/servers/ailtonvivaz/trail/badges/score.svg)](https://glama.ai/mcp/servers/ailtonvivaz/trail)

## 使用命令行

```sh
trail devices list
trail app launch com.example.app
trail snapshot
trail tap "登录" --completion change
trail wait element appears "欢迎"
trail screen image screen.png
```

只有一台设备在运行时，无需指定设备。有多台设备或在脚本中使用时，请参阅[如何选择设备和应用](docs/command-line.md)（英文）。其余命令请运行 `trail --help` 或 `trail <command> --help` 查看；运行 `trail guide` 可以阅读智能体所读的指南。

## 系统要求

- Linux x86_64 或 Windows x64：运行 `trail` 命令和 MCP 服务器。`trail doctor` 会告诉你缺少什么。
- Trail Desktop 需要搭载 Apple 芯片、运行 macOS 26.3 或更高版本的 Mac。
- 使用 iOS 模拟器需要 Xcode；使用 Android 模拟器和手机需要 Android SDK。
- Trail Mobile：iOS 或 iPadOS 26 或更高版本。
- iPhone 和 iPad 真机：iOS 17 或更高版本（已在 iOS 26 和 27 上测试）。用数据线配对后的 Wi-Fi 连接已在 iOS 27 上验证。
- Android 真机：Android 8.0（API 26）或更高版本，通过 USB 或无线调试连接。
- 在 Apple 真机上完整控制 VoiceOver 需要 iOS 27 或更高版本。
- 可安装 `.app`、`.ipa` 和 `.apk` 文件。不支持 Android App Bundle（`.aab`）。

Homebrew 只检查 macOS 的主版本号，因此可能在 26.0–26.2 上安装 Trail，但应用需要 **macOS 26.3 或更高版本**。

## 从源码构建

需要 Xcode 27（macOS 27 SDK）、[Rust](https://rustup.rs) 和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。应用可在 macOS 26.3 或更高版本上运行。

```sh
scripts/build-rust.sh                          # trail 和 traild，位于 rust/target/debug
Apps/TrailDesktop/Scripts/generate-project.sh  # 然后打开 Apps/TrailDesktop/TrailDesktop.xcodeproj
Apps/TrailMobile/Scripts/generate-project.sh
```

仓库不包含任何 Apple 开发团队。Mac 的 Debug 构建和 iOS 模拟器构建可直接使用；要在 iPhone 真机上运行，需要使用你自己的团队。参见 [Apps/Signing.xcconfig](Apps/Signing.xcconfig)。

## 隐私

Trail 无需账号，应用内没有统计分析。Trail Desktop 通过 Sparkle 在 GitHub 上检查更新。

## 项目状态

Trail 目前处于 0.x 阶段，变化很快。命令名称、MCP 工具、协议契约和文件格式在版本之间可能发生变化；每一项此类变更都会列在发行说明的 “Breaking changes” 部分。现在已经可以用智能体和脚本操作模拟器和真机。如果你基于它做自动化，请固定版本。

## 参与贡献

- 推荐使用编程智能体参与开发：[AGENTS.md](AGENTS.md) 和 `.claude/skills` 中的技能会为它提供指引。
- 欢迎报告 bug 和提交修复 bug 的 pull request，并附上一个修复前失败、修复后通过的测试。
- 新功能请先提交提案；提案被接受后，任何人都可以提交 pull request。
- 欢迎通过 pull request 提交翻译，包括新增语言。
- 提交 pull request 之前，请先阅读 [CONTRIBUTING.md](CONTRIBUTING.md)。

## 许可证

Trail 使用 Apache License 2.0 许可。参见 [LICENSE](LICENSE)。
