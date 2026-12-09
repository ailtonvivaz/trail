import Foundation
import MCP
import Synchronization
import Testing
import TrailClient
import TrailLogging

@testable import TrailMCP

@Suite("TrailMCP toolsets")
struct TrailMCPToolsetTests {
    private static func catalog() -> [TrailMCPToolDefinition] {
        TrailMCPToolCatalog.current(
            client: FakeTrailMCPClient(),
            environmentDeviceID: nil,
            logger: TrailLogger(.mcp, "tests")
        )
    }

    // MARK: - The mapping

    @Test("every published tool is in exactly one toolset, and every mapped tool is published")
    func everyToolInOneToolset() {
        let published = Self.catalog().map(\.tool.name)
        var owners: [String: [TrailToolset]] = [:]
        for toolset in TrailToolset.allCases {
            for name in toolset.toolNames { owners[name, default: []].append(toolset) }
        }

        for name in published {
            #expect(owners[name]?.count == 1, "\(name) is in \(owners[name]?.map(\.rawValue) ?? [])")
        }
        #expect(Set(owners.keys) == Set(published), "mapped but not published: \(Set(owners.keys).subtracting(published))")
        #expect(published.count == Set(published).count)
    }

    @Test("basic holds the loop and the toolset tools, and the always-load tools are all in it")
    func basicToolset() {
        let basic = Set(TrailToolset.basic.toolNames)

        #expect(["list_capabilities", "list_toolsets", "set_toolsets"].allSatisfy(basic.contains))
        #expect(Set(TrailMCPToolCatalog.alwaysLoadToolNames).isSubset(of: basic))
        #expect(TrailMCPToolCatalog.alwaysLoadToolNames == ["snapshot", "tap", "type_text", "swipe", "scroll", "list_devices"])
        // Simulator services are advanced.
        #expect(TrailMCPToolsets.toolset(containing: "set_simulator_services") == .advanced)
        #expect(TrailMCPToolsets.toolset(containing: "unknown_tool") == nil)
    }

    @Test("delete_device sits in the device toolset beside forget_device")
    func deleteDeviceToolset() {
        #expect(TrailMCPToolsets.toolset(containing: "delete_device") == .device)
        #expect(TrailMCPToolsets.toolset(containing: "forget_device") == .device)
    }

    @Test("every toolset has a one-line English summary")
    func summaries() {
        for toolset in TrailToolset.allCases {
            #expect(!toolset.summary.isEmpty)
            #expect(!toolset.summary.contains("\n"), "\(toolset.rawValue)")
        }
    }

    @Test("every published tool states all four hints")
    func allFourHints() {
        for definition in Self.catalog() {
            let annotations = definition.tool.annotations
            let name = definition.tool.name
            #expect(annotations.readOnlyHint != nil, "\(name) readOnlyHint")
            #expect(annotations.destructiveHint != nil, "\(name) destructiveHint")
            #expect(annotations.idempotentHint != nil, "\(name) idempotentHint")
            #expect(annotations.openWorldHint != nil, "\(name) openWorldHint")
        }
    }

    // MARK: - Instructions

    @Test("the instructions name the toolsets that are off, with their summary and how to enable")
    func instructionsListOffToolsets() {
        let text = TrailMCPServer.instructions(enabledToolsets: [.basic, .network])

        #expect(text.hasPrefix(TrailMCPServer.instructions))
        #expect(text.contains("set_toolsets"))
        #expect(text.contains("`trail <area> …`"))
        for toolset in TrailToolset.allCases where toolset != .basic && toolset != .network {
            #expect(text.contains("\(toolset.rawValue) (\(toolset.summary))"), "\(toolset.rawValue)")
        }
        #expect(!text.contains("network (\(TrailToolset.network.summary))"))
        #expect(text.utf8.count <= 4_096)
    }

    @Test("with every toolset on the instructions are the static text")
    func instructionsWithoutOffToolsets() {
        #expect(TrailMCPServer.instructions(enabledToolsets: Set(TrailToolset.allCases)) == TrailMCPServer.instructions)
        #expect(TrailMCPServer.instructions.utf8.count <= 2_347)
    }

    // MARK: - list_toolsets / set_toolsets

    @Test("list_toolsets reads every toolset with enabled, summary and tool count")
    func listToolsets() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.toolsets = { TrailToolsetSettings(enabled: [.network]) }
        let tool = try definition("list_toolsets", FakeTrailMCPClient(handlers: handlers))

        #expect(tool.tool.annotations.readOnlyHint == true)
        let result = try await tool.handler([:])
        let output = try #require(result.structuredContent)
        #expect(
            TrailMCPSchemaConformance.violations(of: output, against: try #require(tool.tool.outputSchema)) == []
        )
        let entries = try #require(output.objectValue?["toolsets"]?.arrayValue)
        #expect(entries.count == TrailToolset.allCases.count)
        let network = try #require(entries.first { $0.objectValue?["id"] == .string("network") }?.objectValue)
        #expect(network["enabled"] == .bool(true))
        #expect(network["tools"] == .int(TrailToolset.network.toolNames.count))
        #expect(network["summary"] == .string(TrailToolset.network.summary))
        let basic = try #require(entries.first { $0.objectValue?["id"] == .string("basic") }?.objectValue)
        #expect(basic["enabled"] == .bool(true))
        let logs = try #require(entries.first { $0.objectValue?["id"] == .string("logs") }?.objectValue)
        #expect(logs["enabled"] == .bool(false))
        #expect(output.objectValue?["howToEnable"] == .string(TrailMCPToolsets.howToEnable))
    }

    @Test("set_toolsets enables and disables by id, keeps basic, and says whether anything changed")
    func setToolsets() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.toolsets = { TrailToolsetSettings(enabled: [.network, .logs]) }
        let fake = FakeTrailMCPClient(handlers: handlers)
        let tool = try definition("set_toolsets", fake)

        #expect(tool.tool.annotations.readOnlyHint == false)
        #expect(tool.tool.annotations.destructiveHint == false)
        #expect(tool.tool.annotations.idempotentHint == true)
        #expect(tool.tool.description?.contains("Ask the user") == true)

        let changed = try await tool.handler(["enable": ["device"], "disable": ["logs"]])
        let output = try #require(changed.structuredContent)
        #expect(
            TrailMCPSchemaConformance.violations(of: output, against: try #require(tool.tool.outputSchema)) == []
        )
        #expect(output.objectValue?["enabled"] == ["basic", "device", "network"])
        #expect(output.objectValue?["changed"] == .bool(true))

        let same = try await tool.handler(["enable": ["network"]])
        #expect(same.structuredContent?.objectValue?["changed"] == .bool(false))

        let only = try await tool.handler(["only": ["capture"]])
        #expect(only.structuredContent?.objectValue?["enabled"] == ["basic", "capture"])

        let invocations = await fake.invocations
        #expect(
            invocations == [
                .setToolsets([.basic, .device, .network]),
                .setToolsets([.basic, .network, .logs]),
                .setToolsets([.basic, .capture]),
            ]
        )
    }

    @Test("set_toolsets refuses basic off, unknown ids, no arguments and only with enable")
    func setToolsetsRejects() async throws {
        let fake = FakeTrailMCPClient()
        let tool = try definition("set_toolsets", fake)

        let rejected: [[String: Value]] = [
            ["disable": ["basic"]],
            ["enable": ["nope"]],
            [:],
            ["only": ["network"], "enable": ["logs"]],
        ]
        for arguments in rejected {
            await #expect(throws: TrailMCPArgumentError.self) {
                _ = try await tool.handler(arguments)
            }
        }
        #expect(await fake.invocations.isEmpty)
        #expect(
            TrailMCPArgumentError(message: "Unknown toolset 'nope'. Toolsets: \(TrailMCPToolsets.ids).").message
                .contains("screen-reader")
        )
    }

    @Test("list_capabilities carries the toolsets and how to enable one")
    func capabilitiesCarryToolsets() async throws {
        let fake = FakeTrailMCPClient(
            handlers: .init(toolCapabilities: { _ in capabilityReportFixture() })
        )
        let tool = try definition("list_capabilities", fake)

        let output = try #require(try await tool.handler([:]).structuredContent?.objectValue)
        let toolsets = try #require(output["toolsets"]?.arrayValue)

        #expect(toolsets.count == TrailToolset.allCases.count)
        #expect(output["howToEnable"] == .string(TrailMCPToolsets.howToEnable))
    }

    @Test("inside a pinned session list_toolsets reports what the session publishes, not the saved setting")
    func listToolsetsInPinnedSession() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.toolsets = { TrailToolsetSettings(enabled: [.basic]) }
        let tool = try definition("list_toolsets", FakeTrailMCPClient(handlers: handlers))
        let session = TrailMCPSessionToolsets(enabled: Set(TrailToolset.allCases), pinned: true)

        let result = try await TrailMCPSessionToolsets.$current.withValue(session) { try await tool.handler([:]) }
        let output = try #require(result.structuredContent?.objectValue)
        let entries = try #require(output["toolsets"]?.arrayValue)

        #expect(entries.allSatisfy { $0.objectValue?["enabled"] == .bool(true) })
        #expect(output["pinned"] == .bool(true))
        #expect(output["howToEnable"] == .string(TrailMCPToolsets.pinnedNote))
    }

    @Test("set_toolsets in a pinned session saves the setting and says this session does not change")
    func setToolsetsInPinnedSession() async throws {
        let tool = try definition("set_toolsets", FakeTrailMCPClient())
        let session = TrailMCPSessionToolsets(enabled: [.basic], pinned: true)

        let result = try await TrailMCPSessionToolsets.$current.withValue(session) {
            try await tool.handler(["enable": ["network"]])
        }

        #expect(result.structuredContent?.objectValue?["note"] == .string(TrailMCPToolsets.pinnedNote))
    }

    @Test("list_capabilities still reports when the toolsets cannot be read")
    func capabilitiesWithoutToolsets() async throws {
        var handlers = FakeTrailMCPClient.Handlers(toolCapabilities: { _ in capabilityReportFixture() })
        handlers.toolsets = { throw TrailClientError(code: .protocolMismatch, message: "no toolsets") }
        let tool = try definition("list_capabilities", FakeTrailMCPClient(handlers: handlers))

        let output = try #require(try await tool.handler([:]).structuredContent)

        #expect(output.objectValue?["toolsets"] == nil)
        #expect(output.objectValue?["capabilities"] != nil)
        #expect(
            TrailMCPSchemaConformance.violations(of: output, against: try #require(tool.tool.outputSchema)) == []
        )
    }

    @Test("instructions do not claim toolsets off when the daemon did not answer at start")
    func instructionsWhenUnknown() {
        let text = TrailMCPServer.instructions(enabledToolsets: [.basic], known: false)
        #expect(text.contains(TrailMCPToolsets.unknownLine))
        #expect(!text.contains("Toolsets off in this session"))
    }

    // MARK: - The server follows the toolsets

    @Test(
        "the server lists the daemon's toolsets, names the off ones, and sends list_changed on a change",
        .timeLimit(.minutes(2))
    )
    func listChangedOnTopicChange() async throws {
        let (stream, topic) = AsyncThrowingStream<TrailObserved<TrailToolsetSettings>, any Error>.makeStream()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.toolsets = { TrailToolsetSettings(enabled: [.basic]) }
        handlers.observeToolsets = { stream }
        let fake = FakeTrailMCPClient(handlers: handlers)

        let transports = await InMemoryTransport.createConnectedPair()
        let server = TrailMCPServer(
            catalog: Self.catalog(),
            selection: .default,
            stateClient: fake,
            version: "test"
        )
        let client = Client(name: "trail-mcp-tests", version: "test", configuration: .strict)
        let (changes, changed) = AsyncStream<Void>.makeStream()
        await client.onNotification(ToolListChangedNotification.self) { _ in changed.yield() }

        try await server.start(transport: transports.server)
        let initialized = try await client.connect(transport: transports.client)

        #expect(initialized.capabilities.tools?.listChanged == true)
        let instructions = try #require(initialized.instructions)
        #expect(instructions.contains("network (\(TrailToolset.network.summary))"))
        #expect(instructions.contains("set_toolsets"))

        let before = Set(try await client.listTools().tools.map(\.name))
        #expect(before == Set(TrailToolset.basic.toolNames))

        // The same settings again changes nothing; a new one publishes the toolset and tells the client.
        topic.yield(.value(TrailToolsetSettings(enabled: [.basic]), revision: 1))
        topic.yield(.value(TrailToolsetSettings(enabled: [.basic, .network]), revision: 2))
        for await _ in changes { break }

        let after = Set(try await client.listTools().tools.map(\.name))
        #expect(after == Set(TrailToolset.basic.toolNames + TrailToolset.network.toolNames))

        // A call to a tool of a toolset that is off says how to turn it on.
        topic.yield(.value(TrailToolsetSettings(enabled: [.basic]), revision: 3))
        for await _ in changes { break }
        do {
            let context: RequestContext<CallTool.Result> = try await client.send(
                CallTool.request(.init(name: "get_network_proxy", arguments: [:]))
            )
            _ = try await context.value
            Issue.record("A tool of an off toolset unexpectedly ran.")
        } catch let error as MCPError {
            #expect("\(error)".contains("network"))
            #expect("\(error)".contains("set_toolsets"))
        }

        topic.finish()
        await client.disconnect()
        await server.stop()
        await server.waitUntilCompleted()
    }

    @Test("a daemon that does not answer leaves the default toolsets and the server still starts", .timeLimit(.minutes(1)))
    func unreadableToolsetsFallBackToDefault() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.toolsets = { throw TrailClientError(code: .capabilityUnavailable, message: "no daemon") }
        let fake = FakeTrailMCPClient(handlers: handlers)
        let transports = await InMemoryTransport.createConnectedPair()
        let server = TrailMCPServer(
            catalog: Self.catalog(),
            selection: .default,
            stateClient: fake,
            version: "test"
        )
        let client = Client(name: "trail-mcp-tests", version: "test", configuration: .strict)

        try await server.start(transport: transports.server)
        let initialized = try await client.connect(transport: transports.client)

        let instructions = try #require(initialized.instructions)
        // No answer: the instructions say so instead of claiming the other toolsets off.
        #expect(instructions.contains(TrailMCPToolsets.unknownLine))
        #expect(Set(try await client.listTools().tools.map(\.name)) == Set(TrailToolset.basic.toolNames))

        await client.disconnect()
        await server.stop()
        await server.waitUntilCompleted()
    }

    @Test("a pinned selection does not read the daemon's toolsets", .timeLimit(.minutes(1)))
    func pinnedSelectionIgnoresDaemon() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.toolsets = { throw TrailClientError(code: .internal, message: "must not be read") }
        let fake = FakeTrailMCPClient(handlers: handlers)
        let transports = await InMemoryTransport.createConnectedPair()
        let server = TrailMCPServer(
            catalog: Self.catalog(),
            selection: try TrailMCPToolSelection(toolsetNames: ["all"]),
            stateClient: fake,
            version: "test"
        )
        let client = Client(name: "trail-mcp-tests", version: "test", configuration: .strict)

        try await server.start(transport: transports.server)
        let initialized = try await client.connect(transport: transports.client)

        #expect(initialized.instructions == TrailMCPServer.instructions)
        #expect(try await client.listTools().tools.count == Self.catalog().count)

        await client.disconnect()
        await server.stop()
        await server.waitUntilCompleted()
    }

    private func definition(
        _ name: String,
        _ client: FakeTrailMCPClient
    ) throws -> TrailMCPToolDefinition {
        try #require(
            TrailMCPToolCatalog.current(
                client: client,
                environmentDeviceID: nil,
                logger: TrailLogger(.mcp, "tests")
            ).first { $0.tool.name == name }
        )
    }
}
