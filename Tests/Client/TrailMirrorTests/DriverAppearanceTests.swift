import Testing
import TrailClient
@testable import TrailMirror

@Suite("Driver brand colors and symbols")
struct DriverAppearanceTests {
    @Test("Known agents map to their fixed brand symbol and semantic color")
    func knownAgentBrands() {
        let claude = DriverAppearance.brand(for: TrailClientAuthor(kind: .mcp, instanceID: "1", name: "Claude Code"))
        #expect(claude.symbolName == "trail.agent.claude")
        #expect(claude.color == .systemOrange)

        let codex = DriverAppearance.brand(for: TrailClientAuthor(kind: .mcp, instanceID: "2", name: "Codex"))
        #expect(codex.symbolName == "trail.agent.codex")
        #expect(codex.color == .systemIndigo)

        let openAI = DriverAppearance.brand(for: TrailClientAuthor(kind: .mcp, instanceID: "3", name: "OpenAI Agent"))
        #expect(openAI.symbolName == "trail.agent.codex")
        #expect(openAI.color == .systemIndigo)

        let cursor = DriverAppearance.brand(for: TrailClientAuthor(kind: .mcp, instanceID: "4", name: "Cursor"))
        #expect(cursor.symbolName == "trail.agent.cursor")
        #expect(cursor.color == .systemTeal)

        let grok = DriverAppearance.brand(for: TrailClientAuthor(kind: .mcp, instanceID: "5", name: "Grok Build"))
        #expect(grok.symbolName == "trail.agent.cursor")
        #expect(grok.color == .systemTeal)
    }

    @Test("CLI and unknown agents fall back to terminal/sparkles and systemPurple")
    func fallbackBrands() {
        let cli = DriverAppearance.brand(for: TrailClientAuthor(kind: .cli, instanceID: "6", name: nil))
        #expect(cli.symbolName == "trail.command-line")
        #expect(cli.color == .systemPurple)

        let namedCLI = DriverAppearance.brand(for: TrailClientAuthor(kind: .cli, instanceID: "7", name: "Ghostty"))
        #expect(namedCLI.symbolName == "trail.command-line")
        #expect(namedCLI.color == .systemPurple)

        let unknownMCP = DriverAppearance.brand(for: TrailClientAuthor(kind: .mcp, instanceID: "8", name: "Custom Agent"))
        #expect(unknownMCP.symbolName == "trail.agent")
        #expect(unknownMCP.color == .systemPurple)
    }

    @Test("Registry remembers fixed brand color by author and falls back cleanly by instanceID")
    @MainActor
    func registryAuthorRegistration() throws {
        let registry = DriverAppearanceRegistry()
        let codex = TrailClientAuthor(kind: .mcp, instanceID: "mcp-codex", name: "Codex")
        registry.register(codex)
        let appearance = try #require(registry.appearance(for: "mcp-codex"))
        #expect(appearance.color == .systemIndigo)
        #expect(appearance.symbolName == "trail.agent.codex")
    }
}
