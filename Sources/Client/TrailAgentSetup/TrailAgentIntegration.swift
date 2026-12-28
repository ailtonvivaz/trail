import Foundation
import TrailLogging

/// The coding agents Trail installs its skill into and registers its MCP server with.
public enum TrailAgent: String, CaseIterable, Sendable {
    case claudeCode = "claude-code"
    case codex

    /// The agent's own folder: `CLAUDE_CONFIG_DIR` / `CODEX_HOME` when set (an alias such as
    /// `claudio` runs Claude Code from another folder), else `~/.claude` / `~/.codex`.
    public func configurationDirectory(home: URL, environment: [String: String]) -> URL {
        switch self {
        case .claudeCode:
            Self.directory(environment["CLAUDE_CONFIG_DIR"], home: home)
                ?? home.appendingPathComponent(".claude", isDirectory: true)
        case .codex:
            Self.directory(environment["CODEX_HOME"], home: home)
                ?? home.appendingPathComponent(".codex", isDirectory: true)
        }
    }

    /// The folder the agent loads user skills from.
    func skillsDirectory(home: URL, environment: [String: String]) -> URL {
        configurationDirectory(home: home, environment: environment)
            .appendingPathComponent("skills", isDirectory: true)
    }

    /// The file holding the agent's user-scope MCP servers.
    func mcpConfiguration(home: URL, environment: [String: String]) -> URL {
        switch self {
        case .claudeCode:
            // With CLAUDE_CONFIG_DIR, Claude Code keeps `.claude.json` inside that folder.
            Self.directory(environment["CLAUDE_CONFIG_DIR"], home: home)
                .map { $0.appendingPathComponent(".claude.json") }
                ?? home.appendingPathComponent(".claude.json")
        case .codex:
            configurationDirectory(home: home, environment: environment)
                .appendingPathComponent("config.toml")
        }
    }

    /// The command the agent installs (`claude`, `codex`).
    public var binaryName: String {
        switch self {
        case .claudeCode: "claude"
        case .codex: "codex"
        }
    }

    private static let logger = TrailLogger(.mcp, "agent-detection")

    /// Whether the agent is on this Mac: its configuration folder exists (`CLAUDE_CONFIG_DIR` /
    /// `CODEX_HOME` respected), or its command is in a `PATH` folder, `/opt/homebrew/bin`,
    /// `/usr/local/bin` or `~/.local/bin`. Only the file system is read: no shell, and the agent is
    /// never run.
    public func isDetected(home: URL, environment: [String: String]) -> Bool {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        let folder = configurationDirectory(home: home, environment: environment)
        if manager.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue {
            Self.logger.debug("Agent detected by its folder", ["agent": .public(self)])
            return true
        }
        var folders = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        folders += ["/opt/homebrew/bin", "/usr/local/bin", home.appendingPathComponent(".local/bin").path]
        let found = folders.contains { directory in
            !directory.isEmpty
                && manager.isExecutableFile(
                    atPath: URL(fileURLWithPath: directory).appendingPathComponent(binaryName).path)
        }
        Self.logger.debug("Agent detection by its command", ["agent": .public(self), "found": .public(found)])
        return found
    }

    private static func directory(_ value: String?, home: URL) -> URL? {
        guard let value, !value.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let expanded = value == "~" ? home.path
            : value.hasPrefix("~/") ? home.path + value.dropFirst(1) : value
        return URL(fileURLWithPath: expanded, isDirectory: true)
    }
}

/// The Trail MCP server registered in an agent's user configuration. Trail reads the agent's
/// configuration to report it and registers through the agent's own CLI (`claude mcp add`,
/// `codex mcp add`), never by rewriting the agent's files.
public enum TrailMCPRegistration {
    private static let logger = TrailLogger(.mcp, "agent-registration")

    public enum State: Equatable, Sendable {
        case notRegistered
        /// Registered to start this Trail.
        case registered
        /// Registered to start another command (another Trail install or build).
        case registeredElsewhere(String)
        /// A registration whose settings can only be changed safely in the agent itself.
        case customized
        case unreadable(String)
    }

    public struct Error: Swift.Error, Equatable, CustomStringConvertible, Sendable {
        public let description: String
    }

    /// Runs an agent CLI: arguments without the program name; returns the exit status and output.
    public typealias Runner = @Sendable (_ program: String, _ arguments: [String]) throws -> (
        status: Int32, output: String
    )

    static let serverName = "trail"

    public static func state(
        for agent: TrailAgent,
        home: URL,
        environment: [String: String] = [:],
        trailExecutable: String
    ) -> State {
        do {
            guard let existing = try registration(for: agent, home: home, environment: environment) else {
                return .notRegistered
            }
            return existing.state(relativeTo: trailExecutable)
        } catch ChangeRefused.customSettings {
            logger.debug("The agent manages its own MCP settings", ["agent": .private(agent)])
            return .customized
        } catch {
            return .unreadable(String(describing: error))
        }
    }

    /// The agent CLI recreates a standard registration. Other settings belong to the user and
    /// must stay in the configuration file, including environment values that may contain secrets.
    public enum ChangeRefused: Swift.Error, Equatable, Sendable {
        case customSettings
        case anotherInstallation
        case destinationUnavailable
    }

    private struct Registration: Equatable {
        let command: String
        let standardSettings: Bool

        var canRecreate: Bool {
            let name = TrailMCPRegistration.serverName
            return standardSettings && (command == name || (command.hasPrefix("/") && command.hasSuffix("/" + name)))
        }

        func state(relativeTo executable: String) -> State {
            guard canRecreate else { return .customized }
            return TrailMCPRegistration.sameExecutable(command, executable) ? .registered : .registeredElsewhere(command)
        }

        func needsStablePath(_ executable: String) -> Bool {
            guard command != executable, command.hasPrefix("/"), executable.hasPrefix("/") else { return false }
            let physical = URL(fileURLWithPath: command).resolvingSymlinksInPath()
            // Preserve working aliases, including a cask link that resolves into Applications.
            return physical.path == command && (command.contains("/Cellar/trail/") || command.contains("/Caskroom/trail/"))
                && !executable.contains("/Cellar/") && !executable.contains("/Caskroom/")
        }
    }

    private static func registration(
        for agent: TrailAgent, home: URL, environment: [String: String]
    ) throws -> Registration? {
        let url = agent.mcpConfiguration(home: home, environment: environment)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            logger.debug("Agent has no user configuration", ["agent": .private(String(describing: agent))])
            return nil
        }
        switch agent {
        case .claudeCode:
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Error(description: "\(url.path) is not a JSON object")
            }
            guard let configured = root["mcpServers"] else { return nil }
            guard let servers = configured as? [String: Any] else { throw ChangeRefused.customSettings }
            guard let server = servers[serverName] else { return nil }
            guard let entry = server as? [String: Any], let command = entry["command"] as? String,
                !command.isEmpty
            else { throw ChangeRefused.customSettings }
            let standard = Set(entry.keys).isSubset(of: ["command", "args", "type", "env"])
                && entry["args"] as? [String] == ["mcp"]
                && (entry["type"] == nil || entry["type"] as? String == "stdio")
                && (entry["env"] == nil || (entry["env"] as? [String: Any])?.isEmpty == true)
            return Registration(command: command, standardSettings: standard)
        case .codex:
            guard let text = String(data: data, encoding: .utf8) else { throw ChangeRefused.customSettings }
            return try codexRegistration(in: text)
        }
    }

    /// Whether two commands start the same file: links resolved on both sides, so a registration
    /// through `~/.local/bin/trail` and one through the physical path both count for the Trail
    /// they lead to. A command that is not an absolute path (`trail`, found on `PATH`) is compared
    /// as written.
    static func sameExecutable(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        guard lhs.hasPrefix("/"), rhs.hasPrefix("/") else { return false }
        return URL(fileURLWithPath: lhs).resolvingSymlinksInPath().path
            == URL(fileURLWithPath: rhs).resolvingSymlinksInPath().path
    }

    /// Connecting leaves another installation in place. Only a separate, explicit choice
    /// authorizes switching a standard registration to this installation.
    public static func register(
        for agent: TrailAgent,
        home: URL,
        environment: [String: String] = [:],
        trailExecutable: String,
        replacingAnotherTrail: Bool = false,
        run: Runner = runAgentCLI
    ) throws -> State {
        let existing = try registration(for: agent, home: home, environment: environment)
        if let existing {
            guard existing.canRecreate else { throw ChangeRefused.customSettings }
            let current = existing.state(relativeTo: trailExecutable)
            if current == .registered {
                guard existing.needsStablePath(trailExecutable) else { return current }
            } else {
                guard replacingAnotherTrail else { return current }
            }
        }
        let destination = URL(fileURLWithPath: trailExecutable).resolvingSymlinksInPath()
        func validateDestination() throws {
            var directory: ObjCBool = false
            guard trailExecutable.hasPrefix("/"), trailExecutable.hasSuffix("/" + serverName),
                FileManager.default.fileExists(atPath: trailExecutable, isDirectory: &directory), !directory.boolValue,
                FileManager.default.isExecutableFile(atPath: trailExecutable),
                URL(fileURLWithPath: trailExecutable).resolvingSymlinksInPath().path == destination.path
            else { throw ChangeRefused.destinationUnavailable }
        }

        func readState() -> State {
            state(for: agent, home: home, environment: environment, trailExecutable: trailExecutable)
        }
        try validateDestination()
        // Recheck after validating the destination. A second installation or the user may
        // have edited the entry since the initial read.
        guard try registration(for: agent, home: home, environment: environment) == existing else {
            throw ChangeRefused.anotherInstallation
        }
        do {
            if existing != nil {
                try invoke(agent, removeArguments(for: agent), run: run)
                guard readState() == .notRegistered else { throw ChangeRefused.anotherInstallation }
                try validateDestination()
            }
            try invoke(agent, addArguments(for: agent, trailExecutable: trailExecutable), run: run)
            guard readState() == .registered else { throw ChangeRefused.destinationUnavailable }
            return .registered
        } catch {
            // Another editor may have supplied a new registration between remove and add.
            if let existing, readState() == .notRegistered {
                logger.debug("Restoring the agent's previous Trail command", ["agent": .private(agent)])
                try invoke(agent, addArguments(for: agent, trailExecutable: existing.command), run: run)
            }
            throw error
        }
    }

    public static func unregister(
        for agent: TrailAgent,
        home: URL,
        environment: [String: String] = [:],
        trailExecutable: String,
        run: Runner = runAgentCLI
    ) throws -> State {
        guard let existing = try registration(for: agent, home: home, environment: environment) else {
            return .notRegistered
        }
        guard existing.canRecreate else { throw ChangeRefused.customSettings }
        guard existing.state(relativeTo: trailExecutable) == .registered else { throw ChangeRefused.anotherInstallation }
        guard try registration(for: agent, home: home, environment: environment) == existing else {
            throw ChangeRefused.anotherInstallation
        }
        try invoke(agent, removeArguments(for: agent), run: run)
        guard try registration(for: agent, home: home, environment: environment) == nil else {
            throw ChangeRefused.anotherInstallation
        }
        return .notRegistered
    }

    /// The command a person can run when Trail cannot run the agent's CLI.
    public static func manualCommand(for agent: TrailAgent, trailExecutable: String) -> String {
        ([program(for: agent)] + addArguments(for: agent, trailExecutable: trailExecutable))
            .map { $0.contains(" ") ? "'\($0)'" : $0 }
            .joined(separator: " ")
    }

    static func program(for agent: TrailAgent) -> String {
        switch agent {
        case .claudeCode: "claude"
        case .codex: "codex"
        }
    }

    static func addArguments(for agent: TrailAgent, trailExecutable: String) -> [String] {
        switch agent {
        case .claudeCode: ["mcp", "add", "--scope", "user", serverName, "--", trailExecutable, "mcp"]
        case .codex: ["mcp", "add", serverName, "--", trailExecutable, "mcp"]
        }
    }

    static func removeArguments(for agent: TrailAgent) -> [String] {
        switch agent {
        case .claudeCode: ["mcp", "remove", "--scope", "user", serverName]
        case .codex: ["mcp", "remove", serverName]
        }
    }

    private static func invoke(_ agent: TrailAgent, _ arguments: [String], run: Runner) throws {
        let program = program(for: agent)
        let result: (status: Int32, output: String)
        do {
            result = try run(program, arguments)
        } catch {
            throw Error(description: "Could not run \(program): \(error.localizedDescription)")
        }
        guard result.status == 0 else {
            let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw Error(
                description:
                    "\(program) \(arguments.joined(separator: " ")) failed (\(result.status))\(output.isEmpty ? "" : ": \(output)")"
            )
        }
    }

    /// Recognize the small table the Codex CLI writes. Unknown settings, nested tables and
    /// alternate TOML forms are user-managed, so they are never removed and recreated.
    private static func codexRegistration(in text: String) throws -> Registration? {
        let table = "mcp_servers." + serverName
        // A table header inside a multiline string is data. Leave ambiguous TOML to Codex.
        if text.contains("mcp_servers"), text.contains("\"\"\"") || text.contains("'''") {
            throw ChangeRefused.customSettings
        }
        var section = ""
        var present = false
        var command: String?
        var standard = true
        var hasArguments = false
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            if line.hasPrefix("[") {
                let header = String(line.prefix { $0 != "#" }).filter { !$0.isWhitespace && $0 != "'" && $0 != "\"" }
                if header.contains("\\u") || header.contains("\\U") { throw ChangeRefused.customSettings }
                section = header.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                if section == table {
                    if present || line != "[\(table)]" { standard = false }
                    present = true
                } else if section.hasPrefix(table + ".") {
                    present = true
                    standard = false
                }
                continue
            }
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard section == table else {
                let key = String(parts[0]).filter { !$0.isWhitespace && $0 != "'" && $0 != "\"" }
                if key.contains("\\u") || key.contains("\\U")
                    || key == table || key.hasPrefix(table + ".")
                    || (section == "mcp_servers" && (key == serverName || key.hasPrefix(serverName + ".")))
                    || key == "mcp_servers"
                {
                    throw ChangeRefused.customSettings
                }
                continue
            }
            guard parts.count == 2 else { standard = false; continue }
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            switch parts[0].trimmingCharacters(in: .whitespaces) {
            case "command":
                guard command == nil, let quote = value.first, quote == "\"" || quote == "'",
                    let end = value.dropFirst().firstIndex(of: quote)
                else { throw ChangeRefused.customSettings }
                let path = String(value[..<end].dropFirst())
                guard !path.isEmpty, quote == "'" || !path.contains("\\") else { throw ChangeRefused.customSettings }
                if end != value.index(before: value.endIndex) { standard = false }
                command = path
            case "args":
                if hasArguments || (value != "[\"mcp\"]" && value != "['mcp']") { standard = false }
                hasArguments = true
            default:
                standard = false
            }
        }
        guard present else { return nil }
        guard let command else { throw ChangeRefused.customSettings }
        return Registration(command: command, standardSettings: standard && hasArguments)
    }

    /// Runs the agent's CLI found on `PATH` through `/usr/bin/env`.
    public static let runAgentCLI: Runner = { program, arguments in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [program] + arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
