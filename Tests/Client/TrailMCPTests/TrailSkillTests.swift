import Foundation
import MCP
import Testing
import TrailClient
import TrailInstallation
import TrailLogging

@testable import TrailMCP

@Suite("Trail skill")
struct TrailSkillTests {
    @Test("the skill is SKILL.md and one reference per topic, in reading order")
    func files() {
        let files = TrailSkill.files()
        #expect(files.map(\.path) == ["SKILL.md"] + TrailSkill.topics.map { "references/\($0).md" })
        #expect(TrailSkill.topics == ["workflow", "recovery", "evidence", "accessibility", "commands"])
        #expect(files.allSatisfy { $0.uri.hasPrefix("skill://trail/") && !$0.markdown.isEmpty })
        #expect(files[0].markdown.hasPrefix("---\nname: trail\ndescription: "))
        #expect(TrailSkill.markdown(topic: nil) == files[0].markdown)
        #expect(TrailSkill.markdown(topic: "recovery") == files[2].markdown)
        #expect(TrailSkill.markdown(topic: "unknown") == nil)
    }

    @Test("the skill names only tools this Trail serves")
    func namesOnlyServedTools() {
        let served = Set(catalog().map(\.tool.name))
        // Operation values that share a verb prefix with a tool name are not tool names.
        let operations: Set<String> = ["start_video", "stop_video", "restart_service"]
        let verbs = "get|list|set|start|stop|launch|terminate|install|select|erase|export|use|release|take|forget"
            + "|connect|disconnect|restart|run|cancel|probe|show|rotate|save|delete|control|respond|perform"
            + "|capture|transfer|sample|disable|remove|reset|repair|confirm|wait_for"
        let regex = try! Regex("`((?:\(verbs))_[a-z_]*[a-z])`")
        for file in TrailSkill.files() {
            for match in file.markdown.matches(of: regex) {
                guard let name = match.output[1].substring.map(String.init), !operations.contains(name) else { continue }
                #expect(served.contains(name), "\(file.path) names \(name)")
            }
        }
    }

    @Test("the commands reference lists every tool with its CLI command")
    func commandsReference() {
        let reference = TrailSkill.markdown(topic: "commands") ?? ""
        for definition in catalog() {
            #expect(reference.contains("`\(definition.tool.name)`"), "\(definition.tool.name)")
            #expect(TrailSkill.cliCommands[definition.tool.name] != nil, "\(definition.tool.name) has no CLI")
        }
        #expect(Set(TrailSkill.cliCommands.keys) == Set(catalog().map(\.tool.name)))
        #expect(reference.contains("`erase_app` (erases)"))
        #expect(reference.contains("`list_apps` (read)"))
        #expect(reference.contains("`tap` (changes)"))
        #expect(reference.contains("trail logs export --archive"))
        #expect(reference.contains("--confirm"))
    }

    @Test("the skill explains toolsets and the commands reference is grouped by them")
    func toolsetsInTheSkill() {
        let skill = TrailSkill.files()[0].markdown
        #expect(skill.contains("## Toolsets"))
        #expect(skill.contains("`set_toolsets`"))
        #expect(skill.contains("trail integrations toolsets set"))
        #expect(TrailSkill.cliCommands["list_toolsets"] == "trail integrations toolsets get")
        #expect(TrailSkill.cliCommands["set_toolsets"] == "trail integrations toolsets set")

        let reference = TrailSkill.markdown(topic: "commands") ?? ""
        var cursor = reference.startIndex
        for toolset in TrailToolset.allCases {
            let heading = "\n## \(toolset.rawValue)\n"
            let range = reference.range(of: heading, range: cursor..<reference.endIndex)
            #expect(range != nil, "no section for \(toolset.rawValue), in toolset order")
            if let range { cursor = range.upperBound }
        }
        #expect(reference.contains("`set_toolsets` (changes) → `trail integrations toolsets set`"))
        #expect(!reference.contains("## other"))
    }

    @Test("SKILL.md and each reference fit one read of an agent")
    func sizes() {
        for file in TrailSkill.files() {
            #expect(file.markdown.utf8.count < 16_000, "\(file.path) is \(file.markdown.utf8.count) bytes")
        }
    }

    @Test("SKILL.md and the server instructions stay within their budgets")
    func budgets() {
        let skill = TrailSkill.files()[0].markdown
        #expect(skill.utf8.count <= 2_828, "SKILL.md is \(skill.utf8.count) bytes")
        #expect(TrailMCPServer.instructions.utf8.count <= 2_347)
    }

    @Test("the skill and the instructions name the brief answer, not removed fields")
    func briefVocabulary() {
        let texts = TrailSkill.files().filter { $0.path != "references/commands.md" }.map(\.markdown)
            + [TrailMCPServer.instructions]
        for text in texts {
            #expect(!text.contains("terminalSnapshot"))
            #expect(!text.contains("fillVerification"))
            #expect(!text.contains("whole receipt"))
            #expect(!text.lowercased().contains("baseline"))
        }
        let workflow = TrailSkill.markdown(topic: "workflow") ?? ""
        for word in ["`screen`", "`changed`", "`terminal`"] {
            #expect(workflow.contains(word), "workflow lacks \(word)")
        }
        #expect(TrailSkill.files()[0].markdown.contains("`screen`"))
    }

    private func catalog() -> [TrailMCPToolDefinition] {
        TrailMCPToolCatalog.current(
            client: FakeTrailMCPClient(),
            environmentDeviceID: nil,
            logger: TrailLogger(.mcp, "tests")
        )
    }
}

@Suite("Trail skill installation")
struct TrailSkillInstallationTests {
    private let files = [
        TrailSkill.File(path: "SKILL.md", markdown: "---\nname: trail\n---\n"),
        TrailSkill.File(path: "references/workflow.md", markdown: "# Workflow\n"),
    ]

    @Test("installs, recognizes, updates and removes its own skill", arguments: TrailAgent.allCases)
    func lifecycle(agent: TrailAgent) throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = TrailSkillInstallation.directory(for: agent, home: home)

        #expect(TrailSkillInstallation.state(for: agent, home: home, files: files) == .notInstalled)
        try TrailSkillInstallation.install(for: agent, home: home, files: files)
        #expect(TrailSkillInstallation.state(for: agent, home: home, files: files) == .installed)
        #expect(
            try String(contentsOf: directory.appendingPathComponent("references/workflow.md"), encoding: .utf8)
                == "# Workflow\n")

        try Data("old".utf8).write(to: directory.appendingPathComponent("SKILL.md"))
        #expect(TrailSkillInstallation.state(for: agent, home: home, files: files) == .outdated)
        try TrailSkillInstallation.install(for: agent, home: home, files: files)
        #expect(TrailSkillInstallation.state(for: agent, home: home, files: files) == .installed)

        try TrailSkillInstallation.remove(for: agent, home: home)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test("an extra file makes the skill outdated")
    func extraFile() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try TrailSkillInstallation.install(for: .codex, home: home, files: files)
        let directory = TrailSkillInstallation.directory(for: .codex, home: home)
        try Data("x".utf8).write(to: directory.appendingPathComponent("references/stale.md"))
        #expect(TrailSkillInstallation.state(for: .codex, home: home, files: files) == .outdated)
    }

    @Test("leaves what Trail did not write unless forced")
    func foreign() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = TrailSkillInstallation.directory(for: .claudeCode, home: home)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: directory.appendingPathComponent("SKILL.md"))

        guard case .foreign = TrailSkillInstallation.state(for: .claudeCode, home: home, files: files) else {
            Issue.record("expected foreign")
            return
        }
        #expect(throws: TrailSkillInstallation.Error.self) {
            try TrailSkillInstallation.install(for: .claudeCode, home: home, files: files)
        }
        #expect(throws: TrailSkillInstallation.Error.self) {
            try TrailSkillInstallation.remove(for: .claudeCode, home: home)
        }
        #expect(try String(contentsOf: directory.appendingPathComponent("SKILL.md"), encoding: .utf8) == "mine")

        try TrailSkillInstallation.install(for: .claudeCode, home: home, replacingForeign: true, files: files)
        #expect(TrailSkillInstallation.state(for: .claudeCode, home: home, files: files) == .installed)
    }

    @Test("a link left by an earlier Trail app is foreign")
    func link() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = TrailSkillInstallation.directory(for: .codex, home: home)
        try FileManager.default.createDirectory(
            at: directory.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            atPath: directory.path,
            withDestinationPath: "/Applications/Trail.app/Contents/Resources/runtime/skills/trail"
        )
        #expect(
            TrailSkillInstallation.state(for: .codex, home: home, files: files)
                == .foreign("a link to /Applications/Trail.app/Contents/Resources/runtime/skills/trail"))
        try TrailSkillInstallation.install(for: .codex, home: home, replacingForeign: true, files: files)
        #expect(TrailSkillInstallation.state(for: .codex, home: home, files: files) == .installed)
    }

    private func temporaryHome() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-skill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

@Suite("Trail MCP registration")
struct TrailMCPRegistrationTests {
    private final class Recorder: @unchecked Sendable {
        var calls: [[String]] = []
    }

    @Test("reads Claude Code's user servers and Codex's config")
    func readsState() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(TrailMCPRegistration.state(for: .claudeCode, home: home, trailExecutable: "/t/trail") == .notRegistered)

        try Data(#"{"mcpServers":{"trail":{"command":"/t/trail","args":["mcp"]}}}"#.utf8)
            .write(to: home.appendingPathComponent(".claude.json"))
        #expect(TrailMCPRegistration.state(for: .claudeCode, home: home, trailExecutable: "/t/trail") == .registered)
        #expect(
            TrailMCPRegistration.state(for: .claudeCode, home: home, trailExecutable: "/other/trail")
                == .registeredElsewhere("/t/trail"))

        try FileManager.default.createDirectory(
            at: home.appendingPathComponent(".codex"),
            withIntermediateDirectories: true
        )
        try Data(
            """
            model = "o3"

            [mcp_servers.other]
            command = "x"

            [mcp_servers.trail]
            command = "/t/trail"
            args = ["mcp"]
            """.utf8
        ).write(to: home.appendingPathComponent(".codex/config.toml"))
        #expect(TrailMCPRegistration.state(for: .codex, home: home, trailExecutable: "/t/trail") == .registered)
    }

    @Test("a registration through a link and one through the physical path both count for the Trail they lead to")
    func linksResolveOnBothSides() throws {
        let home = try temporaryHome().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: home) }
        let physical = home.appendingPathComponent("libexec/trail/\(TrailProduct.commandName)")
        let other = home.appendingPathComponent("elsewhere/\(TrailProduct.commandName)")
        let link = home.appendingPathComponent("bin/\(TrailProduct.commandName)")
        try FileManager.default.createDirectory(at: physical.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        for file in [physical, other] { try Data().write(to: file) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: physical)

        func state(registered: String, running: String) throws -> TrailMCPRegistration.State {
            let configuration = home.appendingPathComponent(".claude.json")
            let json = try JSONSerialization.data(withJSONObject: [
                "mcpServers": ["trail": ["command": registered, "args": ["mcp"]]],
            ])
            try json.write(to: configuration)
            return TrailMCPRegistration.state(for: .claudeCode, home: home, trailExecutable: running)
        }

        // Registered through the link, this Trail run from its physical path.
        #expect(try state(registered: link.path, running: physical.path) == .registered)
        // Registered through the physical path, this Trail known by its link.
        #expect(try state(registered: physical.path, running: link.path) == .registered)
        // Another Trail stays another Trail, however it is registered.
        #expect(try state(registered: other.path, running: physical.path) == .registeredElsewhere(other.path))
        #expect(try state(registered: other.path, running: link.path) == .registeredElsewhere(other.path))
        // A command that is not a path is compared as written.
        #expect(try state(registered: "trail", running: physical.path) == .registeredElsewhere("trail"))
    }

    @Test("CLAUDE_CONFIG_DIR and CODEX_HOME move the skill and the MCP configuration, as they do for the agents")
    func configurationDirectories() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let environment = ["CLAUDE_CONFIG_DIR": "~/.claudio", "CODEX_HOME": home.path + "/codex-home"]

        #expect(TrailAgent.claudeCode.skillsDirectory(home: home, environment: environment).path
            == home.path + "/.claudio/skills")
        #expect(TrailAgent.claudeCode.mcpConfiguration(home: home, environment: environment).path
            == home.path + "/.claudio/.claude.json")
        #expect(TrailAgent.codex.mcpConfiguration(home: home, environment: environment).path
            == home.path + "/codex-home/config.toml")
        #expect(TrailAgent.claudeCode.mcpConfiguration(home: home, environment: [:]).path
            == home.path + "/.claude.json")
        #expect(TrailAgent.claudeCode.skillsDirectory(home: home, environment: ["CLAUDE_CONFIG_DIR": " "]).path
            == home.path + "/.claude/skills")

        try FileManager.default.createDirectory(
            at: home.appendingPathComponent(".claudio"),
            withIntermediateDirectories: true
        )
        try Data(#"{"mcpServers":{"trail":{"command":"/t/trail"}}}"#.utf8)
            .write(to: home.appendingPathComponent(".claudio/.claude.json"))
        #expect(TrailMCPRegistration.state(
            for: .claudeCode, home: home, environment: environment, trailExecutable: "/t/trail"
        ) == .registered)
        #expect(TrailMCPRegistration.state(for: .claudeCode, home: home, trailExecutable: "/t/trail")
            == .notRegistered)

        try TrailSkillInstallation.install(for: .claudeCode, home: home, environment: environment)
        #expect(FileManager.default.fileExists(atPath: home.path + "/.claudio/skills/trail/SKILL.md"))
    }

    @Test("registers through the agent's CLI and replaces a trail entry that starts something else")
    func registers() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try Data(#"{"mcpServers":{"trail":{"command":"node"}}}"#.utf8)
            .write(to: home.appendingPathComponent(".claude.json"))
        let recorder = Recorder()

        _ = try TrailMCPRegistration.register(
            for: .claudeCode,
            home: home,
            trailExecutable: "/t/trail",
            run: { program, arguments in
                recorder.calls.append([program] + arguments)
                return (0, "")
            }
        )

        #expect(
            recorder.calls == [
                ["claude", "mcp", "remove", "--scope", "user", "trail"],
                ["claude", "mcp", "add", "--scope", "user", "trail", "--", "/t/trail", "mcp"],
            ])
    }

    @Test("connect rewrites a registration of this Trail by its physical path to the stable path, and keeps one already stable")
    func registerMovesToTheStablePath() throws {
        let home = try temporaryHome().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: home) }
        let physical = home.appendingPathComponent("Cellar/trail/1.0/bin/\(TrailProduct.commandName)")
        let link = home.appendingPathComponent("bin/\(TrailProduct.commandName)")
        try FileManager.default.createDirectory(at: physical.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: physical)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: physical)
        let configuration = home.appendingPathComponent(".claude.json")

        func register(registered: String) throws -> [[String]] {
            try JSONSerialization.data(withJSONObject: [
                "mcpServers": ["trail": ["command": registered, "args": ["mcp"]]],
            ]).write(to: configuration)
            let recorder = Recorder()
            _ = try TrailMCPRegistration.register(
                for: .claudeCode,
                home: home,
                trailExecutable: link.path,
                run: { program, arguments in
                    recorder.calls.append([program] + arguments)
                    return (0, "")
                }
            )
            return recorder.calls
        }

        #expect(try register(registered: physical.path) == [
            ["claude", "mcp", "remove", "--scope", "user", "trail"],
            ["claude", "mcp", "add", "--scope", "user", "trail", "--", link.path, "mcp"],
        ])
        #expect(try register(registered: link.path).isEmpty)
    }

    @Test("a failing agent CLI is an error that says what failed")
    func failure() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(throws: TrailMCPRegistration.Error.self) {
            _ = try TrailMCPRegistration.register(
                for: .codex,
                home: home,
                trailExecutable: "/t/trail",
                run: { _, _ in (1, "boom") }
            )
        }
        #expect(
            TrailMCPRegistration.manualCommand(for: .codex, trailExecutable: "/A B/trail")
                == "codex mcp add trail -- '/A B/trail' mcp")
    }

    private func temporaryHome() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-mcp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
