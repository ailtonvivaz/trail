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

/// The Trail skill written into an agent's skills folder: a copy of `TrailSkill.files()` that
/// Trail owns (a marker file says so) and only Trail replaces or removes.
public enum TrailSkillInstallation {
    public enum State: Equatable, Sendable {
        case notInstalled
        /// Trail's skill, with exactly the files this Trail serves.
        case installed
        /// Trail's skill from another version of Trail.
        case outdated
        /// Something Trail did not write is there (a folder, or a link such as the one an
        /// earlier Trail app made); Trail leaves it alone unless told to replace it.
        case foreign(String)
    }

    public struct Error: Swift.Error, Equatable, CustomStringConvertible, Sendable {
        public let description: String
    }

    static let markerName = ".trail-skill"

    public static func directory(
        for agent: TrailAgent,
        home: URL,
        environment: [String: String] = [:]
    ) -> URL {
        agent.skillsDirectory(home: home, environment: environment)
            .appendingPathComponent(TrailSkill.name, isDirectory: true)
    }

    public static func state(
        for agent: TrailAgent,
        home: URL,
        environment: [String: String] = [:],
        files: [TrailSkill.File] = TrailSkill.files()
    ) -> State {
        let directory = directory(for: agent, home: home, environment: environment)
        let manager = FileManager.default
        if let destination = try? manager.destinationOfSymbolicLink(atPath: directory.path) {
            return .foreign("a link to \(destination)")
        }
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: directory.path, isDirectory: &isDirectory) else {
            return .notInstalled
        }
        guard isDirectory.boolValue,
            manager.fileExists(atPath: directory.appendingPathComponent(markerName).path)
        else {
            return .foreign("a \(isDirectory.boolValue ? "folder" : "file") Trail did not write")
        }
        let current = files.allSatisfy { file in
            (try? String(contentsOf: directory.appendingPathComponent(file.path), encoding: .utf8))
                == file.markdown
        }
        let expected = Set(files.map(\.path) + [markerName])
        let present = Set(relativeFiles(in: directory))
        return current && present == expected ? .installed : .outdated
    }

    /// Writes this Trail's skill. Replaces Trail's own (any version); replaces anything else only
    /// with `replacingForeign`.
    @discardableResult
    public static func install(
        for agent: TrailAgent,
        home: URL,
        environment: [String: String] = [:],
        replacingForeign: Bool = false,
        files: [TrailSkill.File] = TrailSkill.files()
    ) throws -> State {
        let directory = directory(for: agent, home: home, environment: environment)
        let state = state(for: agent, home: home, environment: environment, files: files)
        if case .foreign(let what) = state, !replacingForeign {
            throw Error(
                description:
                    "\(directory.path) is \(what). Trail did not write it and leaves it alone; replace it with --force."
            )
        }
        if state == .installed { return .installed }

        let manager = FileManager.default
        let parent = directory.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        // Write beside the destination, then swap: an agent never reads a half-written skill.
        let staging = parent.appendingPathComponent(".\(TrailSkill.name)-\(UUID().uuidString)")
        do {
            for file in files {
                let url = staging.appendingPathComponent(file.path)
                try manager.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try Data(file.markdown.utf8).write(to: url, options: .atomic)
            }
            try Data("Written by Trail; `trail integrations install-skill` replaces it.\n".utf8)
                .write(to: staging.appendingPathComponent(markerName), options: .atomic)
            if state != .notInstalled {
                try manager.removeItem(at: directory)
            }
            try manager.moveItem(at: staging, to: directory)
        } catch {
            try? manager.removeItem(at: staging)
            throw error
        }
        return .installed
    }

    /// Removes Trail's skill; leaves anything Trail did not write.
    @discardableResult
    public static func remove(
        for agent: TrailAgent,
        home: URL,
        environment: [String: String] = [:]
    ) throws -> State {
        let directory = directory(for: agent, home: home, environment: environment)
        switch state(for: agent, home: home, environment: environment) {
        case .installed, .outdated:
            try FileManager.default.removeItem(at: directory)
            return .notInstalled
        case .notInstalled:
            return .notInstalled
        case .foreign(let what):
            throw Error(description: "\(directory.path) is \(what); Trail does not remove it.")
        }
    }

    private static func relativeFiles(in directory: URL) -> [String] {
        let base = directory.standardizedFileURL.path + "/"
        let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey]
        )
        var paths: [String] = []
        while let url = enumerator?.nextObject() as? URL {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            else { continue }
            paths.append(String(url.standardizedFileURL.path.dropFirst(base.count)))
        }
        return paths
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
        switch registeredCommand(for: agent, home: home, environment: environment) {
        case let .failure(error):
            return .unreadable(error.description)
        case .success(nil):
            return .notRegistered
        case let .success(command?):
            return sameExecutable(command, trailExecutable) ? .registered : .registeredElsewhere(command)
        }
    }

    /// The command the agent's `trail` server starts, as written in its configuration.
    static func registeredCommand(
        for agent: TrailAgent,
        home: URL,
        environment: [String: String]
    ) -> Result<String?, Error> {
        let url = agent.mcpConfiguration(home: home, environment: environment)
        switch agent {
        case .claudeCode:
            guard let data = try? Data(contentsOf: url) else { return .success(nil) }
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return .failure(Error(description: "\(url.path) is not a JSON object"))
            }
            let servers = root["mcpServers"] as? [String: Any]
            return .success((servers?[serverName] as? [String: Any])?["command"] as? String)
        case .codex:
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return .success(nil) }
            return .success(codexCommand(in: text))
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

    /// Registers `trailExecutable mcp` as the agent's `trail` server (user scope), replacing a
    /// `trail` entry that starts something else.
    public static func register(
        for agent: TrailAgent,
        home: URL,
        environment: [String: String] = [:],
        trailExecutable: String,
        run: Runner = runAgentCLI
    ) throws -> State {
        let current = state(for: agent, home: home, environment: environment, trailExecutable: trailExecutable)
        // Registered through this Trail but by another path (the physical one, which a Homebrew
        // upgrade moves): rewrite it to the stable path so it keeps working after an update.
        let written: String?
        switch registeredCommand(for: agent, home: home, environment: environment) {
        case let .success(command):
            written = command
        case let .failure(error):
            // Unreadable config: registered again below, as for any other path.
            logger.debug("Agent MCP registration could not be read", [
                "agent": .private(String(describing: agent)), "reason": .private(String(describing: error)),
            ])
            written = nil
        }
        if current == .registered, written == trailExecutable { return .registered }
        switch current {
        case .registered, .registeredElsewhere:
            try invoke(agent, removeArguments(for: agent), run: run)
        case .notRegistered, .unreadable:
            break
        }
        try invoke(agent, addArguments(for: agent, trailExecutable: trailExecutable), run: run)
        return state(for: agent, home: home, environment: environment, trailExecutable: trailExecutable)
    }

    public static func unregister(
        for agent: TrailAgent,
        home: URL,
        environment: [String: String] = [:],
        trailExecutable: String,
        run: Runner = runAgentCLI
    ) throws -> State {
        switch state(for: agent, home: home, environment: environment, trailExecutable: trailExecutable) {
        case .notRegistered, .unreadable:
            break
        case .registered, .registeredElsewhere:
            try invoke(agent, removeArguments(for: agent), run: run)
        }
        return state(for: agent, home: home, environment: environment, trailExecutable: trailExecutable)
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

    /// `command` of the `[mcp_servers.trail]` table in Codex's `config.toml`.
    static func codexCommand(in text: String) -> String? {
        var inTable = false
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inTable = line == "[mcp_servers.\(serverName)]"
                continue
            }
            guard inTable, line.hasPrefix("command") else { continue }
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "command"
            else { continue }
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            guard value.count >= 2, let quote = value.first, quote == "\"" || quote == "'",
                value.last == quote
            else { return nil }
            return String(value.dropFirst().dropLast())
        }
        return nil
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
