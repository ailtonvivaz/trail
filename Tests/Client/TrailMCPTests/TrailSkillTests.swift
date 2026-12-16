import Foundation
import MCP
import Testing
import TrailClient
import TrailInstallation
import TrailLogging
import TrailWorkspace

@testable import TrailMCP

@Suite("Trail skill")
struct TrailSkillTests {
    @Test("the skill is SKILL.md and one reference per topic, in reading order")
    func files() {
        let files = TrailSkill.files()
        #expect(files.compactMap(\.topic) == TrailSkill.topics)
        #expect(Set(files.map(\.uri)).count == files.count)
        #expect(TrailSkill.topics.last == "commands")
        for topic in ["workflow", "recovery", "accessibility", "evidence", "simulation-media", "simulation-device"] {
            #expect(TrailSkill.topics.contains(topic))
        }
        for file in files {
            #expect(TrailSkill.markdown(topic: file.topic) == file.markdown)
        }
        #expect(files.allSatisfy { $0.uri.hasPrefix("skill://trail/") && !$0.markdown.isEmpty })
        #expect(files[0].markdown.hasPrefix("---\nname: trail\ndescription: "))
        #expect(TrailSkill.markdown(topic: nil) == files[0].markdown)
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
        #expect(skill.utf8.count <= 2_900, "SKILL.md is \(skill.utf8.count) bytes")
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

    @Test("Every relative link resolves within its skill and every file is reachable")
    func links() throws {
        let packages = TrailSkill.packages(files: TrailSkill.files())
        #expect(packages.map(\.name) == [
            "trail", "trail-accessibility", "trail-debugging", "trail-evidence",
            "trail-scenarios", "trail-simulation", "trail-testing",
        ])
        for package in packages {
            let files = Dictionary(uniqueKeysWithValues: package.files.map { ($0.path, $0.markdown) })
            let entry = try #require(files["SKILL.md"])
            #expect(entry.utf8.count <= 2_900, "\(package.name) should defer details to references")
            #expect(entry.hasPrefix("---\nname: \(package.name)\ndescription: "))
            var visited = Set<String>()
            #expect(files.keys.contains { $0.hasPrefix("references/") })
            var pending = ["SKILL.md"]
            if package.name == "trail" {
                #expect(entry.contains("`trail guide commands`"))
                pending.append("references/commands.md")
            }
            while let path = pending.popLast() {
                guard visited.insert(path).inserted else { continue }
                let markdown = try #require(files[path], "\(package.name)/\(path)")
                for match in markdown.matches(of: /\]\(([^)]+)\)/) {
                    let directory = (path as NSString).deletingLastPathComponent
                    pending.append((directory as NSString).appendingPathComponent(String(match.output.1)))
                }
            }
            #expect(visited == Set(files.keys))
        }
    }

    @Test("The package embeds every product guide byte for byte")
    func embeddedMarkdown() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = root.appendingPathComponent("skills")
        let enumerator = try #require(FileManager.default.enumerator(atPath: directory.path))
        let source = enumerator.compactMap { $0 as? String }.filter { $0.hasSuffix(".md") }
        let files = TrailSkill.guides
        let names = files.map { "\($0.package)/\($0.path)" }
        #expect(source.sorted() == names.sorted())
        for (name, file) in zip(names, files) {
            let bytes = try Data(contentsOf: directory.appendingPathComponent(name))
            #expect(bytes == Data(file.markdown.utf8))
        }
    }

    @Test("Relative resource links resolve to the same bytes as the installed file")
    func resourceLinks() throws {
        let guides = TrailSkill.guides
        for file in guides {
            let base = try #require(URL(string: file.uri))
            for match in file.markdown.matches(of: /\]\(([^)]+)\)/) {
                let path = String(match.output.1)
                let url = try #require(URL(string: path, relativeTo: base)?.absoluteString)
                let target = try #require(guides.first { $0.matches(uri: url) })
                #expect(target.package == file.package)
                #expect(target.path == path)
            }
        }
    }

    @Test("Every distributed Scenario example parses with the shipping YAML reader")
    func scenario() throws {
        var counts = [String: Int]()
        for file in TrailSkill.guides {
            for example in file.markdown.matches(of: /```yaml\n([^`]+)```/) {
                let scenario = try ScenarioParser.parse(String(example.output.1)).get()
                counts[try #require(file.topic)] = scenario.steps.count
            }
        }
        #expect(counts == ["scenarios-example": 5, "scenarios-authoring": 7])
    }

    @Test("The reader guide covers the commands this build exposes")
    func readerCommands() throws {
        let guide = TrailSkill.guides.filter { $0.package == "trail-accessibility" }.map(\.markdown).joined()
        let tool = try #require(catalog().first { $0.tool.name == "perform_screen_reader_action" })
        for name in [
            "first", "last", "next", "previous", "activate", "longPress", "escape", "magicTap",
            "rotorNext", "rotorPrevious", "rotorUp", "rotorDown", "scrollUp", "scrollDown", "scrollLeft", "scrollRight",
        ] {
            #expect(guide.contains("`\(name)`"))
            let arguments: Value = .object(["operation": .string("do"), "command": .string(name)])
            #expect(TrailMCPSchemaConformance.violations(of: arguments, against: tool.tool.inputSchema) == [])
        }
    }

    @Test("The published MCP examples match the input schemas")
    func schemas() throws {
        let tools = Dictionary(uniqueKeysWithValues: catalog().map { ($0.tool.name, $0.tool) })
        let root = TrailSkill.files()[0].markdown
        let tap = try exampleText("workflow")
        #expect(root.contains(tap))
        let scenarios = try #require(TrailSkill.markdown(topic: "scenarios"))
        let schema = try #require(scenarios.firstMatch(of: /`(\{[^`]+\})`/))
        let arguments = try JSONDecoder().decode(Value.self, from: Data(schema.output.1.utf8))
        let getScenario = try #require(tools["get_scenario"])
        #expect(TrailMCPSchemaConformance.violations(of: arguments, against: getScenario.inputSchema) == [])
        for (topic, name) in [
            ("workflow", "tap"), ("testing-waits", "wait_for_element"),
            ("accessibility-reader", "get_screen_reader"), ("evidence-video", "capture_screen"),
            ("accessibility-tree", "get_accessibility_tree"), ("accessibility-speech", "get_screen_reader"),
            ("accessibility-rotor", "perform_screen_reader_action"),
        ] {
            let tool = try #require(tools[name])
            let example = try example(topic)
            #expect(TrailMCPSchemaConformance.violations(of: example, against: tool.inputSchema) == [])
        }
    }

    @Test("The documented tap reaches the current reference once even when delivery is uncertain")
    func uncertainTap() async throws {
        let failure = TrailClientError(code: .actionOutcomeUnknown, message: "Disconnected after dispatch")
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.performInput = { _, _, _, _ in throw failure }
        let client = FakeTrailMCPClient(handlers: handlers)
        let tools = InputTool.definitions(client: client, environmentDeviceID: "ios-simulator:example")
        let tap = try #require(tools.first { $0.tool.name == "tap" })
        let arguments = try #require(example("workflow").objectValue)
        await #expect(throws: failure) { try await tap.handler(arguments) }
        let calls = await client.invocations
        #expect(calls.count == 1)
        guard case let .performInput(device, action, _, completion, _) = calls.first else {
            Issue.record("Expected one tap")
            return
        }
        let query = try ElementQuery(elementID: "e12")
        #expect(device == "ios-simulator:example")
        #expect(action == .element(.tap(application: .foreground, query: query)))
        #expect(completion.mode == .change)
        #expect(completion.applicationID == nil)
    }

    private func example(_ topic: String) throws -> Value {
        try JSONDecoder().decode(Value.self, from: Data(exampleText(topic).utf8))
    }

    private func exampleText(_ topic: String) throws -> String {
        let guide = try #require(TrailSkill.markdown(topic: topic))
        let json = try #require(guide.firstMatch(of: /```json\n([^`]+)```/))
        return String(json.output.1).trimmingCharacters(in: .whitespacesAndNewlines)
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

    @Test("An edited Trail skill, extra files and a replaced marker are outdated, and an update restores them",
          arguments: ["SKILL.md", "references/workflow.md", ".hidden", ".trail-skill"])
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
