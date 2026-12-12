import Testing
import TrailClient
import TrailMCP

@testable import TrailCommandLine

@Suite("Trail MCP command parsing")
struct TrailMCPParsingTests {
    @Test("mcp is a first-class async subcommand")
    func commandSurface() async throws {
        let command = try await TrailCommand.asyncParseAsRoot(["mcp"])
        let mcp = try #require(command as? MCPCommand.Serve)
        #expect(mcp.selection.toolsetNames.isEmpty)
        #expect(mcp.selection.toolNames.isEmpty)
        #expect(mcp.maximumConcurrentCalls == 8)
    }

    @Test("mcp with only a toolset still routes to serve, as registered integrations call it")
    func defaultSubcommandRouting() async throws {
        let command = try await TrailCommand.asyncParseAsRoot(["mcp", "--toolset", "basic"])
        let serve = try #require(command as? MCPCommand.Serve)
        #expect(serve.selection.toolsetNames == ["basic"])
    }

    @Test("mcp catalog parses selection and json")
    func catalogParsing() async throws {
        let command = try await TrailCommand.asyncParseAsRoot([
            "mcp", "catalog", "--toolset", "basic", "--json",
        ])
        let catalog = try #require(command as? MCPCommand.Catalog)
        #expect(catalog.selection.toolsetNames == ["basic"])
        #expect(catalog.json)
    }

    @Test("mcp parses toolsets, exact tools, and concurrency")
    func toolsetCommandSurface() async throws {
        let command = try await TrailCommand.asyncParseAsRoot([
            "mcp",
            "--toolset", "device",
            "--toolset", "network",
            "--tool", "get_logs",
            "--max-concurrent-calls", "3",
        ])
        let mcp = try #require(command as? MCPCommand.Serve)

        #expect(mcp.selection.toolsetNames == ["device", "network"])
        #expect(mcp.selection.toolNames == ["get_logs"])
        #expect(mcp.maximumConcurrentCalls == 3)
    }

    @Test("mcp client identity is explicit and recognizable")
    func clientIdentity() {
        let client = MCPCommand.makeClient(environment: [:])

        #expect(client.clientKind == .mcp)
        #expect(client.clientInstanceID.hasPrefix("mcp-"))
        #expect(client.clientInstanceID.count > "mcp-".count)
    }
}

@Suite("Trail CLI guide")
struct TrailGuideCommandTests {
    @Test("trail help <topic> reads the skill topic; other help stays ArgumentParser's")
    func helpTopicAlias() {
        #expect(TrailCLIMain.arguments(from: ["help", "recovery"]) == ["guide", "recovery"])
        #expect(TrailCLIMain.arguments(from: ["help", "devices"]) == ["help", "devices"])
        #expect(TrailCLIMain.arguments(from: ["help", "tap"]) == ["help", "tap"])
        #expect(TrailCLIMain.arguments(from: ["devices"]) == ["devices"])
    }

    @Test("The CLI parses the examples shipped in the guides")
    func guideExamples() async throws {
        for file in TrailSkill.files() where file.path != "references/commands.md" {
            let inline = file.markdown.matches(of: /`(trail [^`\n]+)`/).map { String($0.output.1) }
            let blocks = file.markdown.split(separator: "\n").filter { $0.hasPrefix("trail ") }.map(String.init)
            for command in inline + blocks {
                let arguments = command.split(separator: " ").dropFirst().map(String.init)
                let parsed = try await TrailCommand.asyncParseAsRoot(arguments)
                if let tap = parsed as? InputTapCommand, tap.value == "@e12" {
                    let query = try tap.selector.query(value: tap.value)
                    let expected = try ElementQuery(elementID: "e12")
                    #expect(query == expected)
                    let plain = try tap.selector.query(value: "e12")
                    let literal = try ElementQuery(value: "e12")
                    #expect(plain == literal)
                }
            }
        }
    }

    @Test("every CLI command the skill names is a trail subcommand")
    func skillCommandsExist() {
        let subcommands = Set(
            TrailCommand.configuration.subcommands.map { $0.configuration.commandName ?? "" }
        )
        for file in TrailSkill.files() {
            for match in file.markdown.matches(of: /`trail ([a-z-]+)/) {
                #expect(subcommands.contains(String(match.output.1)), "\(file.path): trail \(match.output.1)")
            }
        }
    }
}
