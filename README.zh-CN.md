# Trail

Trail 可在 Mac 上运行、检查并自动化 iOS 和 Android 设备（模拟器、仿真器和真机），应用能做的一切，AI 智能体也可以通过命令行（CLI）和 MCP 服务器完成。

<!-- screenshot: pending -->

[English](README.md) | [Português (Brasil)](README.pt-BR.md) | [简体中文](README.zh-CN.md)

## 安装

Trail Desktop（Mac 应用，内含 `trail` 命令行工具和 MCP 服务器）：

```sh
brew install --cask ailtonvivaz/tap/trail
```

也可以从 [GitHub Releases](https://github.com/ailtonvivaz/trail/releases) 下载 DMG，然后把 Trail 拖到“应用程序”文件夹。

Trail Remote（iPhone 和 iPad）可通过 TestFlight 获取：<!-- testflight link pending -->

## 系统要求

- Apple 芯片的 Mac，macOS 26.3 或更高版本。
- 使用 iOS 模拟器需要 Xcode；使用 Android 仿真器和设备需要 Android SDK。
- Trail Remote：iOS 或 iPadOS 26.0 或更高版本。

## 使用

```sh
trail devices list                                  # devices Trail can see
trail app launch com.example.app --device <device>  # start an app
trail snapshot --app com.example.app --device <device>  # read the screen, one line per element
trail tap "Sign in" --app com.example.app --device <device>  # tap by accessibility ID or visible text
trail screen image screen.png --device <device>     # write the current screen to a file
```

其余命令请运行 `trail --help` 或 `trail <command> --help` 查看。要连接 AI 智能体，请运行 `trail integrations install-skill claude-code`（或 `codex`），并在智能体中把 `trail mcp` 注册为 MCP 服务器。

## 从源码构建

需要 Xcode 27（macOS 27 SDK）和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。应用可在 macOS 26.3 或更高版本上运行。

```sh
swift build                                    # library targets
swift build --package-path Executables         # trail and traild
Apps/TrailDesktop/Scripts/generate-project.sh  # then open Apps/TrailDesktop/TrailDesktop.xcodeproj
Apps/TrailRemote/Scripts/generate-project.sh
```

仓库不包含任何 Apple 开发团队。Mac 的 Debug 构建和 iOS 模拟器构建可直接使用；要在 iPhone 真机上运行，需要使用你自己的团队。参见 [Apps/Signing.xcconfig](Apps/Signing.xcconfig)。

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
