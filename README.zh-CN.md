# Trail

[![最新版本](https://img.shields.io/github/v/release/ailtonvivaz/trail)](https://github.com/ailtonvivaz/trail/releases/latest)
[![许可证：Apache 2.0](https://img.shields.io/badge/license-Apache%202.0-blue)](LICENSE)
[![macOS 26.3+，Apple 芯片](https://img.shields.io/badge/macOS-26.3%2B%20%C2%B7%20Apple%20silicon-black)](https://gettrail.dev)
[![通过 TestFlight 获取 Trail Mobile](https://img.shields.io/badge/Trail%20Mobile-TestFlight-blue)](https://testflight.apple.com/join/d6vz8WXF)
[![Glama 上的 Trail MCP 服务器](https://glama.ai/mcp/servers/ailtonvivaz/trail/badges/score.svg)](https://glama.ai/mcp/servers/ailtonvivaz/trail)

Trail 可在 Mac 上运行、检查并自动化 iOS 和 Android 设备（模拟器、仿真器和真机），应用能做的一切，AI 智能体也可以通过命令行（CLI）和 MCP 服务器完成。

[网站](https://gettrail.dev)

<img src="docs/assets/hero.webp" alt="Mac 版 Trail：设备侧边栏、运行示例咖啡应用 Bean 的 iPhone 17 Pro 模拟器，以及实时显示无障碍树的 Elements 检查器。" width="1280">

[English](README.md) | [Português (Brasil)](README.pt-BR.md) | [简体中文](README.zh-CN.md)

## 安装

Trail Desktop（Mac 应用，内含 `trail` 命令行工具和 MCP 服务器）：

```sh
brew install --cask ailtonvivaz/tap/trail
```

也可以下载 [Trail.dmg](https://github.com/ailtonvivaz/trail/releases/latest/download/Trail.dmg)，然后把 Trail 拖到“应用程序”文件夹。

通过 [TestFlight 获取适用于 iPhone 和 iPad 的 Trail Mobile](https://testflight.apple.com/join/d6vz8WXF)。需要 iOS 或 iPadOS 26 或更高版本。

<!-- screenshot: docs/assets/mobile.webp — pending -->

### 让智能体帮你配置

将以下内容粘贴到 Claude Code 或 Codex。[安装指南](https://gettrail.dev/install.md)会指导智能体安装和配置 Trail：

```text
在这台 Mac 上安装 Trail 并将它连接到你自己。请按照 https://gettrail.dev/install.md 操作
```

## 系统要求

- Apple 芯片的 Mac，macOS 26.3 或更高版本。
- 使用 iOS 模拟器需要 Xcode；使用 Android 仿真器和设备需要 Android SDK。
- Trail Mobile：iOS 或 iPadOS 26.0 或更高版本。
- iPhone 和 iPad 真机：iOS 17 或更高版本（已在 iOS 26 和 27 上测试）。通过数据线配对后的 Wi-Fi 连接已在 iOS 27 上验证。
- Android 真机：Android 8.0（API 26）或更高版本，支持 USB 或无线调试。
- 在 Apple 真机上完整控制 VoiceOver 需要 iOS 27 或更高版本。
- 支持安装 `.app`、`.ipa` 和 `.apk` 文件。不支持 Android App Bundle（`.aab`）。

Homebrew 仅检查 macOS 的主版本号，因此可能在 26.0–26.2 上安装 Trail，但应用需要 **macOS 26.3 或更高版本**。

## 连接智能体

首次启动时，Trail Desktop 的引导流程可通过 Agents 页面连接 Claude Code 或 Codex。也可以在终端中注册 MCP 服务器并安装 Trail 技能：

```sh
trail integrations connect claude-code
trail integrations install-skill claude-code
```

使用 Codex 时，将 `claude-code` 替换为 `codex`。其他 MCP 客户端可将 `trail mcp` 注册为本地 stdio 服务器。

Trail 会让这些技能保持最新，并覆盖任何修改；如需自定义，请在它们旁边创建你自己的技能。

## 使用

```sh
trail devices list                                  # devices Trail can see
trail app launch com.example.app --device <device>  # start an app
trail snapshot --app com.example.app --device <device>  # read the screen, one line per element
trail tap "Sign in" --app com.example.app --device <device>  # tap by accessibility ID or visible text
trail screen image screen.png --device <device>     # write the current screen to a file
```

其余命令请运行 `trail --help` 或 `trail <command> --help` 查看。

## 从源码构建

需要 Xcode 27（macOS 27 SDK）和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。应用可在 macOS 26.3 或更高版本上运行。

```sh
swift build                                    # library targets
swift build --package-path Executables         # trail and traild
Apps/TrailDesktop/Scripts/generate-project.sh  # then open Apps/TrailDesktop/TrailDesktop.xcodeproj
Apps/TrailMobile/Scripts/generate-project.sh
```

仓库不包含任何 Apple 开发团队。Mac 的 Debug 构建和 iOS 模拟器构建可直接使用；要在 iPhone 真机上运行，需要使用你自己的团队。参见 [Apps/Signing.xcconfig](Apps/Signing.xcconfig)。

## 隐私

Trail 应用内不包含分析追踪功能，仅通过 Sparkle 在 GitHub 上检查更新。

## 项目状态

Trail 目前处于 0.x 阶段，迭代很快。命令名称、MCP 工具、协议契约和文件格式在版本之间可能发生变化；每一项此类变更都会列在发行说明的 “Breaking changes” 部分。它现在已经可以用于通过智能体和脚本操控模拟器、仿真器和真机。如果你基于它做自动化，请固定版本。

## 参与贡献

- 推荐使用编程智能体（coding agent）参与开发：[AGENTS.md](AGENTS.md) 和 `.claude/skills` 中的技能会为它提供指引。
- 欢迎报告 bug 和提交修复 bug 的 pull request，并附上一个修复前失败、修复后通过的测试。
- 新功能请先提交提案；提案被接受后，任何人都可以提交 pull request。
- 欢迎通过 pull request 提交翻译，包括新增语言。
- 提交 pull request 之前，请先阅读 [CONTRIBUTING.md](CONTRIBUTING.md)。

## 许可证

Trail 使用 Apache License 2.0 许可。参见 [LICENSE](LICENSE)。
