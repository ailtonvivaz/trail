import Foundation
import TrailClient
import TrailAgentSetup

/// Toolbar tabs in Trail Desktop Settings.
enum DesktopSettingsTab: String, CaseIterable, Identifiable, Sendable {
    case general
    case platforms
    case agents
    case remoteAccess
    case networkSharing

    var id: String { rawValue }

    var localizedTitle: LocalizedStringResource {
        switch self {
        case .general: "settings.tab.general"
        case .platforms: "settings.tab.platforms"
        case .agents: "settings.tab.agents"
        case .remoteAccess: "settings.tab.remote"
        case .networkSharing: "settings.tab.network"
        }
    }

    var systemImage: String {
        switch self {
        case .general: "trail.settings"
        case .platforms: "trail.setup"
        case .agents: "trail.agent"
        case .remoteAccess: "trail.devices"
        case .networkSharing: "trail.network"
        }
    }
}

extension TrailQuitDevicesPolicy {
    var localizedTitle: LocalizedStringResource {
        switch self {
        case .ask: "settings.general.quit.ask"
        case .shutDown: "settings.general.quit.shut_down"
        case .keepRunning: "settings.general.quit.keep_running"
        }
    }
}

/// The Quit Trail alert's checkbox ("Also shut down simulators and emulators") as the person last left it, when the
/// devices policy is `ask`. Only this Mac's alert memory: the policy itself lives in the daemon
/// (`TrailQuitSettings`).
enum QuitTrailAlertMemory {
    static let shutdownCheckboxKey = "QuitTrailShutsDownDevices"

    static func lastCheckboxChoice(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: shutdownCheckboxKey)
    }

    static func saveLastCheckboxChoice(_ shutDown: Bool, to defaults: UserDefaults = .standard) {
        defaults.set(shutDown, forKey: shutdownCheckboxKey)
    }
}

enum DesktopLaunchAtLoginStatus: Equatable, Sendable {
    case enabled
    case requiresApproval
    case disabled
    case unavailable

    var isEnabled: Bool {
        self == .enabled || self == .requiresApproval
    }
}

/// Coding agents supported by `TrailAgentIntegration` in the Desktop Settings › Agents tab.
enum DesktopAgentKind: String, CaseIterable, Identifiable, Sendable {
    case claudeCode = "claude-code"
    case codex

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        }
    }

    var symbolName: String {
        switch self {
        case .claudeCode: "trail.agent.claude"
        case .codex: "trail.agent.codex"
        }
    }

    var trailAgent: TrailAgent {
        switch self {
        case .claudeCode: .claudeCode
        case .codex: .codex
        }
    }

    var mcpConfigDisplayPath: String {
        switch self {
        case .claudeCode: "~/.claude.json"
        case .codex: "~/.codex/config.toml"
        }
    }
}

/// Who has the settings controller running (`DesktopSettingsController.activate(owner:)`). It follows the
/// agents' files and the command link while any owner is active, and stops when the last one leaves.
enum DesktopSettingsOwner: Hashable, Sendable {
    case settingsWindow
    case onboarding
}

enum DesktopAgentMCPState: Equatable, Sendable {
    case notRegistered
    case registered
    case registeredElsewhere(String)
    case customized
    case unreadable(String)
}

enum DesktopAgentSkillState: Equatable, Sendable {
    case notInstalled
    case installed
    case outdated
    case foreign(String)
}

struct DesktopAgentIntegrationSnapshot: Identifiable, Equatable, Sendable {
    let agent: DesktopAgentKind
    let mcpState: DesktopAgentMCPState
    let skillState: DesktopAgentSkillState
    /// The agent is on this Mac (its folder or its command, `TrailAgent.isDetected`); the onboarding
    /// lists only these. Settings lists every supported agent.
    var isDetected = false

    var id: DesktopAgentKind { agent }

    /// Connected when MCP is registered to this Trail (or another Trail that the user can repoint).
    var isConnected: Bool {
        switch mcpState {
        case .registered, .registeredElsewhere: true
        case .notRegistered, .customized, .unreadable: false
        }
    }

    var isRegisteredToThisTrail: Bool {
        mcpState == .registered
    }

    var registeredElsewherePath: String? {
        if case let .registeredElsewhere(path) = mcpState { return path }
        return nil
    }

    var unreadableReason: String? {
        if case let .unreadable(reason) = mcpState { return reason }
        return nil
    }

    var foreignSkillReason: String? {
        if case let .foreign(reason) = skillState { return reason }
        return nil
    }

    var needsSkillUpdate: Bool {
        isRegisteredToThisTrail && (skillState == .outdated || skillState == .notInstalled)
    }
}

/// Manual stdio MCP command and JSON snippet for any compatible client ("Other Client…").
/// Always uses the stable absolute path of Trail's CLI executable, because macOS GUI apps ignore
/// interactive shell PATHs.
struct DesktopManualMCPConfiguration: Equatable, Sendable {
    let executablePath: String

    var command: String {
        let quoted = executablePath.contains(" ") ? "\"\(executablePath)\"" : executablePath
        return "\(quoted) mcp"
    }

    var json: String {
        let escaped = executablePath
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        {
          "mcpServers": {
            "trail": {
              "command": "\(escaped)",
              "args": ["mcp"]
            }
          }
        }
        """
    }
}
