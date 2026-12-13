import Foundation

/// Who a client is, as the mirror shows it to the person: the kind of client, an instance id that
/// stays the same for the whole session of whoever drives the device, and a display name.
///
/// Identity is the session, not the tool: two Claude Code sessions are two clients. An agent that
/// calls the CLI once per command is one client for its whole session, because its instance id
/// comes from the agent's session id, not from the CLI process.
public struct TrailClientIdentity: Sendable, Hashable {
    public let kind: TrailClientKind
    public let instanceID: String
    /// Data, never localized copy ("Claude Code", "Ghostty"); nil when nothing names the client.
    public let name: String?

    public init(kind: TrailClientKind, instanceID: String, name: String?) {
        self.kind = kind
        self.instanceID = instanceID
        self.name = name.flatMap(Self.sanitizedName)
    }

    /// At most this many UTF-8 bytes of name travel (`X-Trail-Client-Name`).
    public static let maximumNameBytes = 64

    /// Trims, drops control characters and cuts to `maximumNameBytes` on a character boundary;
    /// nil when nothing is left.
    static func sanitizedName(_ raw: String) -> String? {
        let cleaned = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        var result = ""
        for character in cleaned {
            guard result.utf8.count + String(character).utf8.count <= maximumNameBytes else { break }
            result.append(character)
        }
        return result.isEmpty ? nil : result
    }
}

/// An agent Trail recognizes when it drives the CLI or connects over MCP.
public struct KnownAgent: Sendable, Hashable {
    /// Short, stable id used in instance ids ("claude", "codex").
    public let id: String
    /// What the mirror shows ("Claude Code").
    public let name: String
    /// Executable names this agent runs as (parent process chain of the CLI).
    let executables: Set<String>
    /// `clientInfo.name` values its MCP client sends in `initialize`.
    let mcpClientNames: Set<String>

    public static let all: [KnownAgent] = [
        KnownAgent(id: "claude", name: "Claude Code", executables: ["claude"], mcpClientNames: ["claude-code", "claude code", "claude"]),
        KnownAgent(id: "codex", name: "Codex", executables: ["codex"], mcpClientNames: ["codex", "codex-mcp-client", "codex_mcp_client"]),
        KnownAgent(id: "cursor", name: "Cursor", executables: ["cursor-agent"], mcpClientNames: ["cursor", "cursor-vscode"]),
        KnownAgent(id: "gemini", name: "Gemini CLI", executables: ["gemini"], mcpClientNames: ["gemini-cli", "gemini"]),
        KnownAgent(id: "opencode", name: "OpenCode", executables: ["opencode"], mcpClientNames: ["opencode"]),
    ]

    /// The agent an MCP `clientInfo.name` stands for, if Trail knows it.
    public static func forMCPClientName(_ name: String) -> KnownAgent? {
        let key = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return all.first { $0.mcpClientNames.contains(key) }
    }

    /// The agent a process is, by its executable or, for an agent run by an interpreter (`node`
    /// running Gemini CLI) or through a launcher, by its first arguments.
    static func forProcess(_ process: ClientParentProcess) -> KnownAgent? {
        let candidates = [process.executablePath] + process.arguments.prefix(2)
        for candidate in candidates {
            if let agent = forExecutable(candidate) { return agent }
        }
        return nil
    }

    static func forExecutable(_ path: String) -> KnownAgent? {
        var name = (path as NSString).lastPathComponent.lowercased()
        for suffix in [".js", ".mjs", ".cjs"] where name.hasSuffix(suffix) {
            name.removeLast(suffix.count)
        }
        return all.first { agent in
            agent.executables.contains(name)
                // npm's Codex runs a vendor binary named for its platform triple.
                || agent.executables.contains { name.hasPrefix($0 + "-") && name.hasSuffix("-apple-darwin") }
        }
    }
}

/// One process above the CLI: its pid, executable path and first arguments (argv[0...]).
public struct ClientParentProcess: Sendable, Hashable {
    public let pid: Int32
    public let executablePath: String
    public let arguments: [String]

    public init(pid: Int32, executablePath: String, arguments: [String] = []) {
        self.pid = pid
        self.executablePath = executablePath
        self.arguments = arguments
    }
}

/// Works out who runs the CLI, in order: an agent that says so in the environment (with its
/// session id), an agent among the parent processes (by executable or arguments), the terminal
/// (`TERM_PROGRAM`, one client per terminal session), or nothing but the CLI itself.
public enum ClientIdentityDetector {
    public static func cli(
        environment: [String: String],
        parentProcesses: [ClientParentProcess],
        fallbackInstanceID: String
    ) -> TrailClientIdentity {
        if let session = identityToken(environment["TRAIL_SESSION_ID"]) {
            return TrailClientIdentity(kind: .cli, instanceID: "cli-task-\(session)", name: environment["TERM_PROGRAM"].flatMap(terminalName))
        }
        if let thread = identityToken(environment["CODEX_THREAD_ID"]) {
            return TrailClientIdentity(kind: .cli, instanceID: "cli-codex-\(thread)", name: "Codex")
        }
        // Claude Code exports these to every command its tools run.
        if environment["CLAUDECODE"] == "1" {
            let agent = KnownAgent.all[0]
            if let session = identityToken(environment["CLAUDE_CODE_SESSION_ID"]) {
                return TrailClientIdentity(kind: .cli, instanceID: "cli-\(agent.id)-\(session)", name: agent.name)
            }
            if let pid = identityToken(environment["CLAUDE_PID"]) {
                return TrailClientIdentity(kind: .cli, instanceID: "cli-\(agent.id)-pid-\(pid)", name: agent.name)
            }
        }
        for process in parentProcesses {
            if let agent = KnownAgent.forProcess(process) {
                return TrailClientIdentity(kind: .cli, instanceID: "cli-\(agent.id)-pid-\(process.pid)", name: agent.name)
            }
        }
        return TrailClientIdentity(
            kind: .cli,
            instanceID: terminalSessionInstanceID(environment: environment, parentProcesses: parentProcesses)
                ?? fallbackInstanceID,
            name: environment["TERM_PROGRAM"].flatMap(terminalName)
        )
    }

    /// One id for every command typed in the same terminal session, so a person running the CLI
    /// by hand is one client: the terminal's own session id, else the shell that runs the CLI.
    static func terminalSessionInstanceID(
        environment: [String: String],
        parentProcesses: [ClientParentProcess]
    ) -> String? {
        // Ids unique on the Mac (they carry a UUID); a pane or window number is only unique
        // inside one terminal process, so those terminals fall back to the shell.
        for key in ["TERM_SESSION_ID", "ITERM_SESSION_ID"] {
            if let token = identityToken(environment[key].map(sanitizedToken)) {
                return "cli-term-\(token)"
            }
        }
        return parentProcesses.first.map { "cli-term-pid-\($0.pid)" }
    }

    /// A raw session id with every character an instance id does not take turned into `-`.
    static func sanitizedToken(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        return String(String.UnicodeScalarView(raw.unicodeScalars.map {
            allowed.contains($0) && $0.isASCII ? $0 : "-"
        }))
    }

    /// The name a terminal's `TERM_PROGRAM` stands for.
    static func terminalName(_ program: String) -> String? {
        switch program.lowercased() {
        case "": nil
        case "apple_terminal": "Terminal"
        case "iterm.app": "iTerm2"
        case "vscode": "VS Code"
        case "ghostty": "Ghostty"
        case "wezterm": "WezTerm"
        case "warpterminal": "Warp"
        default: program
        }
    }

    package static func isValidSessionID(_ value: String) -> Bool {
        identityToken(value) != nil
    }

    /// A value safe inside an instance id: letters, digits, `-`, `_`, `.`, at most 64 bytes.
    static func identityToken(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, raw.utf8.count <= 64 else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        guard raw.unicodeScalars.allSatisfy({ allowed.contains($0) && $0.isASCII }) else { return nil }
        return raw
    }
}

#if os(macOS)
    import Darwin

    extension ClientIdentityDetector {
        /// The CLI's parent processes, nearest first, up to `limit` (launchd ends the chain).
        public static func liveParentProcesses(limit: Int = 8) -> [ClientParentProcess] {
            var chain: [ClientParentProcess] = []
            var pid = getppid()
            while pid > 1, chain.count < limit {
                guard let path = executablePath(of: pid) else { break }
                chain.append(ClientParentProcess(pid: pid, executablePath: path, arguments: arguments(of: pid)))
                guard let parent = parentPID(of: pid), parent != pid else { break }
                pid = parent
            }
            return chain
        }

        private static func executablePath(of pid: pid_t) -> String? {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            guard length > 0 else { return nil }
            return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }

        /// A process's first arguments (`KERN_PROCARGS2`); empty when it cannot be read (another
        /// user's process).
        private static func arguments(of pid: pid_t, limit: Int = 3) -> [String] {
            var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
            var size = 0
            guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
            var buffer = [UInt8](repeating: 0, count: size)
            guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return [] }
            let argc = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
            // argc, the executable path, NUL padding, then argv's NUL-terminated strings.
            var index = MemoryLayout<Int32>.size
            while index < size, buffer[index] != 0 { index += 1 }
            while index < size, buffer[index] == 0 { index += 1 }
            var arguments: [String] = []
            while index < size, arguments.count < min(argc, limit) {
                let start = index
                while index < size, buffer[index] != 0 { index += 1 }
                arguments.append(String(decoding: buffer[start ..< index], as: UTF8.self))
                index += 1
            }
            return arguments
        }

        private static func parentPID(of pid: pid_t) -> pid_t? {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            return pid_t(info.pbi_ppid)
        }
    }
#endif

extension ClientIdentityDetector {
    /// The identity of this CLI process: who runs it (agent session, parent agent, terminal), with a
    /// fresh `cli-<uuid>` when nothing longer-lived names it.
    public static func currentCLI(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> TrailClientIdentity {
        #if os(macOS)
            let parents = liveParentProcesses()
        #else
            let parents: [ClientParentProcess] = []
        #endif
        return cli(
            environment: environment,
            parentProcesses: parents,
            fallbackInstanceID: "cli-\(UUID().uuidString.lowercased())"
        )
    }

    /// The identity of an MCP server process before `initialize`: no name yet.
    public static func mcp() -> TrailClientIdentity {
        TrailClientIdentity(kind: .mcp, instanceID: "mcp-\(UUID().uuidString.lowercased())", name: nil)
    }

    /// The name an MCP client's `clientInfo.name` shows as: the agent Trail knows, else the value as
    /// sent (data, never localized).
    public static func mcpDisplayName(clientInfoName: String) -> String? {
        if let agent = KnownAgent.forMCPClientName(clientInfoName) { return agent.name }
        return TrailClientIdentity.sanitizedName(clientInfoName)
    }
}
