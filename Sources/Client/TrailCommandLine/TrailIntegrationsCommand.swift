import ArgumentParser
import Foundation
import TrailInstallation
import TrailLogging
import TrailMCP

/// Puts Trail in the user's coding agents: the Trail skill in their skills folder and the Trail
/// MCP server in their configuration.
struct IntegrationsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "integrations",
        abstract: "Install the Trail skill and register the Trail MCP server in Claude Code and Codex.",
        subcommands: [
            IntegrationsStatusCommand.self,
            IntegrationsInstallSkillCommand.self,
            IntegrationsConnectCommand.self,
            IntegrationsToolsetsCommand.self,
        ],
        defaultSubcommand: IntegrationsStatusCommand.self
    )

    static var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    /// `CLAUDE_CONFIG_DIR` and `CODEX_HOME` pick the agent folder, as they do for the agents.
    static var environment: [String: String] { ProcessInfo.processInfo.environment }

    /// The `trail` an agent should start (the shared decision in `TrailInstallation`).
    static var trailExecutable: TrailStableExecutable {
        let current = TrailExecutable.current
        return TrailStableExecutable.current(
            link: TrailCommandLink(home: home, environment: environment, executable: current),
            invoked: TrailExecutable.invoked,
            current: current
        )
    }

    /// Same, installing the command link first when it is missing.
    static func trailExecutableEnsuringLink() -> TrailStableExecutable {
        let current = TrailExecutable.current
        return TrailStableExecutable.ensureCommandLink(
            link: TrailCommandLink(home: home, environment: environment, executable: current),
            invoked: TrailExecutable.invoked,
            current: current
        )
    }

    static func agents(_ name: String) throws -> [TrailAgent] {
        if name == "all" { return TrailAgent.allCases }
        guard let agent = TrailAgent(rawValue: name) else {
            throw ValidationError("Unknown agent '\(name)'. Agents: claude-code, codex, all.")
        }
        return [agent]
    }

    static func describe(_ state: TrailSkillInstallation.State) -> String {
        switch state {
        case .notInstalled: "not installed"
        case .installed: "installed"
        case .outdated: "installed from another Trail version (install-skill updates it)"
        case .foreign(let what): "not Trail's: \(what) (install-skill --force replaces it)"
        }
    }

    static func describe(_ state: TrailMCPRegistration.State) -> String {
        switch state {
        case .notRegistered: "not registered"
        case .registered: "registered"
        case .registeredElsewhere(let command): "registered to \(command) (connect points it here)"
        case .unreadable(let reason): "unknown: \(reason)"
        }
    }
}

struct IntegrationsStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show whether each agent is detected and whether the Trail skill and MCP server are in it."
    )

    mutating func run() throws {
        for agent in TrailAgent.allCases {
            let home = IntegrationsCommand.home
            let environment = IntegrationsCommand.environment
            let skill = TrailSkillInstallation.state(for: agent, home: home, environment: environment)
            let mcp = TrailMCPRegistration.state(
                for: agent,
                home: home,
                environment: environment,
                trailExecutable: IntegrationsCommand.trailExecutable.path
            )
            print("\(agent.rawValue) (\(agent.configurationDirectory(home: home, environment: environment).path))")
            print("  detected  \(agent.isDetected(home: home, environment: environment))")
            print("  skill  \(IntegrationsCommand.describe(skill))")
            print("  mcp    \(IntegrationsCommand.describe(mcp))")
        }
    }
}

struct IntegrationsInstallSkillCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install-skill",
        abstract: "Write this Trail's skill into an agent's skills folder (claude-code, codex, or all)."
    )

    @Argument(help: "claude-code, codex, or all.") var agent: String
    @Flag(name: .long, help: "Remove Trail's skill instead.") var remove = false
    @Flag(name: .long, help: "Replace a skill folder or link Trail did not write.") var force = false

    mutating func run() throws {
        for agent in try IntegrationsCommand.agents(agent) {
            let home = IntegrationsCommand.home
            do {
                let environment = IntegrationsCommand.environment
                let state =
                    remove
                    ? try TrailSkillInstallation.remove(for: agent, home: home, environment: environment)
                    : try TrailSkillInstallation.install(
                        for: agent,
                        home: home,
                        environment: environment,
                        replacingForeign: force
                    )
                let path = TrailSkillInstallation.directory(for: agent, home: home, environment: environment).path
                print("\(agent.rawValue): skill \(IntegrationsCommand.describe(state)) (\(path))")
            } catch let error as TrailSkillInstallation.Error {
                throw ValidationError("\(agent.rawValue): \(error.description)")
            }
        }
    }
}

struct IntegrationsConnectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "connect",
        abstract: "Register this Trail's MCP server in an agent (claude-code, codex, or all) through its CLI."
    )

    @Argument(help: "claude-code, codex, or all.") var agent: String
    @Flag(name: .long, help: "Unregister Trail's MCP server instead.") var remove = false

    mutating func run() throws {
        // Connecting is the first reason an agent needs `trail` on a path that stays: install the
        // command link when it is missing (removing a registration changes nothing on disk).
        let stable = remove ? IntegrationsCommand.trailExecutable : IntegrationsCommand.trailExecutableEnsuringLink()
        let executable = stable.path
        if !remove, let warning = stable.warning {
            FileHandle.standardError.write(Data(("warning: " + warning + "\n").utf8))
        }
        for agent in try IntegrationsCommand.agents(agent) {
            let home = IntegrationsCommand.home
            do {
                let environment = IntegrationsCommand.environment
                let state =
                    remove
                    ? try TrailMCPRegistration.unregister(
                        for: agent,
                        home: home,
                        environment: environment,
                        trailExecutable: executable
                    )
                    : try TrailMCPRegistration.register(
                        for: agent,
                        home: home,
                        environment: environment,
                        trailExecutable: executable
                    )
                print("\(agent.rawValue): mcp \(IntegrationsCommand.describe(state))")
            } catch let error as TrailMCPRegistration.Error {
                throw ValidationError(
                    "\(agent.rawValue): \(error.description)\nRun it yourself: "
                        + TrailMCPRegistration.manualCommand(for: agent, trailExecutable: executable)
                )
            }
        }
    }
}
