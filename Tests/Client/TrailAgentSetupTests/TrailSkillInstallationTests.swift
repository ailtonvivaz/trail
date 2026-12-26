import Foundation
import Testing
import TrailInstallation
import TrailLogging

@testable import TrailAgentSetup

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

        let next = [files[0], TrailSkill.File(path: "references/workflow.md", markdown: "# Updated\n")]
        #expect(TrailSkillInstallation.state(for: agent, home: home, files: next) == .outdated)
        try TrailSkillInstallation.install(for: agent, home: home, files: next)
        #expect(TrailSkillInstallation.state(for: agent, home: home, files: next) == .installed)

        try TrailSkillInstallation.remove(for: agent, home: home)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test("Both agents receive the exact guides and repeated installs and removals are safe",
          arguments: TrailAgent.allCases)
    func distribution(agent: TrailAgent) throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let env = ["CLAUDE_CONFIG_DIR": "~/claude", "CODEX_HOME": home.path + "/codex"]
        let parent = agent.skillsDirectory(home: home, environment: env)
        for _ in 0..<2 {
            try TrailSkillInstallation.install(for: agent, home: home, environment: env)
            #expect(TrailSkillInstallation.state(for: agent, home: home, environment: env) == .installed)
        }
        for package in TrailSkill.packages(files: TrailSkill.files()) {
            let dir = parent.appendingPathComponent(package.name)
            for file in package.files {
                let data = try Data(contentsOf: dir.appendingPathComponent(file.path))
                #expect(data == Data(file.markdown.utf8))
            }
        }
        for _ in 0..<2 {
            try TrailSkillInstallation.remove(for: agent, home: home, environment: env)
            #expect(TrailSkillInstallation.state(for: agent, home: home, environment: env) == .notInstalled)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path) == [])
    }

    @Test("An edited Trail skill and extra files are outdated, and an update restores them",
          arguments: ["SKILL.md", "references/workflow.md", ".hidden"])
    func edited(path: String) throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = TrailSkillInstallation.directory(for: .codex, home: home)
        try TrailSkillInstallation.install(for: .codex, home: home)
        try Data("mine".utf8).write(to: directory.appendingPathComponent(path))
        #expect(TrailSkillInstallation.state(for: .codex, home: home) == .outdated)
        try TrailSkillInstallation.install(for: .codex, home: home)
        #expect(TrailSkillInstallation.state(for: .codex, home: home) == .installed)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(".hidden").path))
        try assertNothingLeftBeside(directory.deletingLastPathComponent())
    }

    @Test("A folder written by Trail 0.1.0 is outdated, never foreign, and is updated and removed")
    func legacyFolder() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = FileManager.default
        let directory = TrailSkillInstallation.directory(for: .claudeCode, home: home)
        try manager.createDirectory(at: directory.appendingPathComponent("references"), withIntermediateDirectories: true)
        try Data("Written by Trail; `trail integrations install-skill` replaces it.\n".utf8).write(to: directory.appendingPathComponent(".trail-skill"))
        try Data("old skill".utf8).write(to: directory.appendingPathComponent("SKILL.md"))
        try Data("old reference".utf8).write(to: directory.appendingPathComponent("references/old.md"))

        #expect(TrailSkillInstallation.state(for: .claudeCode, home: home) == .outdated)
        try TrailSkillInstallation.install(for: .claudeCode, home: home)
        #expect(TrailSkillInstallation.state(for: .claudeCode, home: home) == .installed)
        #expect(!manager.fileExists(atPath: directory.appendingPathComponent("references/old.md").path))

        try Data("Written by Trail; `trail integrations install-skill` replaces it.\n".utf8).write(to: directory.appendingPathComponent(".trail-skill"))
        try TrailSkillInstallation.remove(for: .claudeCode, home: home)
        #expect(TrailSkillInstallation.state(for: .claudeCode, home: home) == .notInstalled)
    }

    @Test("A folder without Trail's marker blocks the update and only a forced install deletes it, with no backup")
    func specialistConflict() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = FileManager.default
        let config = TrailAgent.codex.configurationDirectory(home: home, environment: [:])
        let parent = config.appendingPathComponent("skills")
        let foreign = parent.appendingPathComponent("trail-simulation")
        try manager.createDirectory(at: foreign, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: foreign.appendingPathComponent("notes"))
        guard case .foreign = TrailSkillInstallation.state(for: .codex, home: home) else {
            Issue.record("expected foreign")
            return
        }
        #expect(throws: TrailSkillInstallation.Error.self) {
            try TrailSkillInstallation.install(for: .codex, home: home)
        }
        #expect(throws: TrailSkillInstallation.Error.self) {
            try TrailSkillInstallation.remove(for: .codex, home: home)
        }
        #expect(try manager.contentsOfDirectory(atPath: parent.path) == ["trail-simulation"])
        try TrailSkillInstallation.install(for: .codex, home: home, replacingForeign: true)
        #expect(TrailSkillInstallation.state(for: .codex, home: home) == .installed)
        #expect(!manager.fileExists(atPath: foreign.appendingPathComponent("notes").path))
        try assertNothingLeftBeside(parent)
    }

    @Test("A linked skills parent is never followed even on explicit replacement")
    func linkedParent() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = FileManager.default
        let parent = TrailAgent.codex.skillsDirectory(home: home, environment: [:])
        try manager.createDirectory(at: parent.deletingLastPathComponent(), withIntermediateDirectories: true)
        let outside = home.appendingPathComponent("outside")
        try manager.createDirectory(at: outside, withIntermediateDirectories: false)
        try manager.createSymbolicLink(at: parent, withDestinationURL: outside)
        #expect(throws: TrailSkillInstallation.Error.self) {
            try TrailSkillInstallation.install(for: .codex, home: home, replacingForeign: true)
        }
        #expect(try manager.contentsOfDirectory(atPath: outside.path) == [])
    }

    @Test("A missing specialist can be restored without replacing the other skills")
    func missingSkill() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try TrailSkillInstallation.install(for: .codex, home: home)
        let parent = TrailAgent.codex.skillsDirectory(home: home, environment: [:])
        try FileManager.default.removeItem(at: parent.appendingPathComponent("trail-evidence"))
        #expect(TrailSkillInstallation.state(for: .codex, home: home) == .outdated)
        try TrailSkillInstallation.install(for: .codex, home: home)
        #expect(TrailSkillInstallation.state(for: .codex, home: home) == .installed)
    }

    @Test("A failed write keeps the old skill and leaves nothing behind")
    func failedWriteKeepsTheOldSkill() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = TrailSkillInstallation.directory(for: .claudeCode, home: home)
        try TrailSkillInstallation.install(for: .claudeCode, home: home, files: files)
        try Data("edited".utf8).write(to: directory.appendingPathComponent("SKILL.md"))
        let broken = files + [TrailSkill.File(path: String(repeating: "a", count: 300) + ".md", markdown: "x")]

        #expect(throws: (any Error).self) {
            try TrailSkillInstallation.install(for: .claudeCode, home: home, files: broken)
        }
        #expect(try String(contentsOf: directory.appendingPathComponent("SKILL.md"), encoding: .utf8) == "edited")
        try assertNothingLeftBeside(directory.deletingLastPathComponent())
    }

    @Test("A link into a Trail.app bundle is Trail's even when broken: the link is replaced, never its destination")
    func linkIntoTrailApp() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = FileManager.default
        let directory = TrailSkillInstallation.directory(for: .codex, home: home)
        try manager.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.createSymbolicLink(
            atPath: directory.path,
            withDestinationPath: "/Applications/Trail.app/Contents/Resources/runtime/skills/trail"
        )
        #expect(TrailSkillInstallation.state(for: .codex, home: home, files: files) == .outdated)
        try TrailSkillInstallation.install(for: .codex, home: home, files: files)
        #expect(TrailSkillInstallation.state(for: .codex, home: home, files: files) == .installed)
        #expect(try manager.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory)

        // A link that resolves keeps its destination untouched, on update and on removal.
        let app = home.appendingPathComponent("Trail.app/Contents/skills/trail")
        try manager.createDirectory(at: app, withIntermediateDirectories: true)
        try Data("bundle".utf8).write(to: app.appendingPathComponent("SKILL.md"))
        try manager.removeItem(at: directory)
        try manager.createSymbolicLink(at: directory, withDestinationURL: app)
        #expect(TrailSkillInstallation.state(for: .codex, home: home, files: files) == .outdated)
        try TrailSkillInstallation.install(for: .codex, home: home, files: files)
        #expect(TrailSkillInstallation.state(for: .codex, home: home, files: files) == .installed)
        try TrailSkillInstallation.remove(for: .codex, home: home)
        #expect(try String(contentsOf: app.appendingPathComponent("SKILL.md"), encoding: .utf8) == "bundle")
    }

    @Test("A link anywhere else is foreign: only a forced install replaces the link, never its destination")
    func linkElsewhere() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = FileManager.default
        let directory = TrailSkillInstallation.directory(for: .codex, home: home)
        let mine = home.appendingPathComponent("my-skill")
        try manager.createDirectory(at: mine, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: mine.appendingPathComponent("SKILL.md"))
        try manager.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: directory, withDestinationURL: mine)

        guard case .foreign = TrailSkillInstallation.state(for: .codex, home: home, files: files) else {
            Issue.record("expected foreign")
            return
        }
        #expect(throws: TrailSkillInstallation.Error.self) {
            try TrailSkillInstallation.install(for: .codex, home: home, files: files)
        }
        try TrailSkillInstallation.install(for: .codex, home: home, replacingForeign: true, files: files)
        #expect(TrailSkillInstallation.state(for: .codex, home: home, files: files) == .installed)
        #expect(try String(contentsOf: mine.appendingPathComponent("SKILL.md"), encoding: .utf8) == "mine")
    }

    @Test("At start-up only outdated skills of an agent registered to this Trail are updated")
    func updatesOutdatedAtStartUp() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = TrailSkillInstallation.directory(for: .claudeCode, home: home)
        func registered(_ command: String) throws {
            try Data(#"{"mcpServers":{"trail":{"command":"\#(command)","args":["mcp"]}}}"#.utf8)
                .write(to: home.appendingPathComponent(".claude.json"))
        }
        func update() throws -> Bool {
            try TrailSkillInstallation.updateIfOutdated(for: .claudeCode, home: home, trailExecutable: "/t/trail")
        }

        try registered("/t/trail")
        #expect(try !update())
        #expect(TrailSkillInstallation.state(for: .claudeCode, home: home) == .notInstalled)

        try TrailSkillInstallation.install(for: .claudeCode, home: home)
        try Data("old".utf8).write(to: directory.appendingPathComponent("SKILL.md"))
        try registered("/other/trail")
        #expect(try !update())
        #expect(TrailSkillInstallation.state(for: .claudeCode, home: home) == .outdated)

        try registered("/t/trail")
        #expect(try update())
        #expect(TrailSkillInstallation.state(for: .claudeCode, home: home) == .installed)
        #expect(try !update())

        try FileManager.default.removeItem(at: directory.appendingPathComponent(".trail-skill"))
        #expect(try !update())
        #expect(try String(contentsOf: directory.appendingPathComponent("SKILL.md"), encoding: .utf8)
            == TrailSkill.files().first { $0.path == "SKILL.md" && $0.package == TrailSkill.name }?.markdown)
    }

    /// Nothing of the staging folder stays beside the skills, and no backup is kept.
    private func assertNothingLeftBeside(_ parent: URL) throws {
        for folder in [parent, parent.deletingLastPathComponent()] {
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(!names.contains { $0.hasPrefix(".trail-") && $0 != ".trail-skill" }, "\(names)")
        }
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
