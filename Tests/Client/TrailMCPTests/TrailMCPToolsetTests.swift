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
        #expect(text.contains(TrailMCPToolsets.howToEnable))
        #expect(text.utf8.count <= 4_096)
    }

    @Test("a pinned session says its toolsets are fixed, not how to turn one on")
    func instructionsOfAPinnedSession() {
        let text = TrailMCPServer.instructions(enabledToolsets: [.basic], pinned: true)

        #expect(text.contains(TrailMCPToolsets.pinnedNote))
        #expect(!text.contains(TrailMCPToolsets.howToEnable))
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
        #expect(network["saved"] == .bool(true))
        #expect(network["tools"] == .int(TrailToolset.network.toolNames.count))
        #expect(network["summary"] == .string(TrailToolset.network.summary))
        let basic = try #require(entries.first { $0.objectValue?["id"] == .string("basic") }?.objectValue)
        #expect(basic["enabled"] == .bool(true))
        let logs = try #require(entries.first { $0.objectValue?["id"] == .string("logs") }?.objectValue)
        #expect(logs["enabled"] == .bool(false))
        #expect(logs["saved"] == .bool(false))
        #expect(output.objectValue?["howToEnable"] == .string(TrailMCPToolsets.howToEnable))
    }

    @Test("set_toolsets changes only the session that calls it, keeps basic, and says whether anything changed")
    func setToolsets() async throws {
        let fake = FakeTrailMCPClient()
        let tool = try definition("set_toolsets", fake)
        let publication = Self.publication(enabled: [.network, .logs])

        #expect(tool.tool.annotations.readOnlyHint == false)
        #expect(tool.tool.annotations.destructiveHint == false)
        #expect(tool.tool.annotations.idempotentHint == true)
        #expect(tool.tool.description?.contains("without asking") == true)

        try await TrailMCPToolPublication.$current.withValue(publication) {
            let changed = try await tool.handler(["enable": ["device"], "disable": ["logs"]])
            let output = try #require(changed.structuredContent)
            #expect(
                TrailMCPSchemaConformance.violations(of: output, against: try #require(tool.tool.outputSchema)) == []
            )
            #expect(output.objectValue?["enabled"] == ["basic", "device", "network"])
            #expect(output.objectValue?["saved"] == nil)
            #expect(output.objectValue?["changed"] == .bool(true))
            #expect(output.objectValue?["note"] == .string(TrailMCPToolsets.reloadNote))
            #expect(await publication.definition(named: "erase_app") != nil)
            #expect(await publication.definition(named: "get_logs") == nil)

            let same = try await tool.handler(["enable": ["network"]])
            #expect(same.structuredContent?.objectValue?["changed"] == .bool(false))

            let only = try await tool.handler(["only": ["capture"]])
            #expect(only.structuredContent?.objectValue?["enabled"] == ["basic", "capture"])
        }

        #expect(await publication.session == TrailMCPSessionToolsets(enabled: [.basic, .capture], pinned: false))
        #expect(await fake.invocations.isEmpty)
    }

    @Test("with save, set_toolsets changes the setting too, without what the session turned on for itself")
    func setToolsetsSaves() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.toolsets = { TrailToolsetSettings(enabled: [.logs]) }
        let fake = FakeTrailMCPClient(handlers: handlers)
        let tool = try definition("set_toolsets", fake)
        let publication = Self.publication(enabled: [.logs])

        let result = try await TrailMCPToolPublication.$current.withValue(publication) {
            _ = try await tool.handler(["enable": ["network"]])
            return try await tool.handler(["enable": ["capture"], "save": true])
        }

        let output = try #require(result.structuredContent)
        #expect(
            TrailMCPSchemaConformance.violations(of: output, against: try #require(tool.tool.outputSchema)) == []
        )
        #expect(output.objectValue?["enabled"] == ["basic", "network", "logs", "capture"])
        #expect(output.objectValue?["saved"] == ["basic", "logs", "capture"])
        #expect(output.objectValue?["changed"] == .bool(true))
        #expect(await fake.invocations == [.setToolsets([.basic, .logs, .capture])])
    }

    @Test("set_toolsets refuses basic off, unknown ids, no arguments and only with enable, saved or not")
    func setToolsetsRejects() async throws {
        let fake = FakeTrailMCPClient()
        let tool = try definition("set_toolsets", fake)
        let publication = Self.publication(enabled: [.basic])

        let rejected: [[String: Value]] = [
            ["disable": ["basic"]],
            ["enable": ["nope"]],
            [:],
            ["only": ["network"], "enable": ["logs"]],
        ]
        for arguments in rejected + rejected.map({ $0.merging(["save": true]) { $1 } }) {
            await #expect(throws: TrailMCPArgumentError.self) {
                _ = try await TrailMCPToolPublication.$current.withValue(publication) {
                    try await tool.handler(arguments)
                }
            }
        }
        #expect(await publication.session.enabled == [.basic])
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
        let publication = TrailMCPToolPublication(fixed: [tool])

        let result = try await TrailMCPToolPublication.$current.withValue(publication) { try await tool.handler([:]) }
        let output = try #require(result.structuredContent?.objectValue)
        let entries = try #require(output["toolsets"]?.arrayValue)

        #expect(entries.allSatisfy { $0.objectValue?["enabled"] == .bool(true) })
        #expect(entries.filter { $0.objectValue?["saved"] == .bool(true) }.map { $0.objectValue?["id"] } == ["basic"])
        #expect(output["pinned"] == .bool(true))
        #expect(output["howToEnable"] == .string(TrailMCPToolsets.pinnedNote))
    }

    @Test("a pinned session never changes: set_toolsets says so, and with save changes only the setting")
    func setToolsetsInPinnedSession() async throws {
        let fake = FakeTrailMCPClient()
        let tool = try definition("set_toolsets", fake)
        let publication = Self.publication(selection: .init(toolsets: [.basic]), enabled: [.basic])

        try await TrailMCPToolPublication.$current.withValue(publication) {
            let refusal = await #expect(throws: TrailMCPArgumentError.self) {
                try await tool.handler(["enable": ["network"]])
            }
            #expect(refusal?.message == TrailMCPToolsets.pinnedNote)
            #expect(await fake.invocations.isEmpty)

            let saved = try await tool.handler(["enable": ["network"], "save": true])
            let output = try #require(saved.structuredContent?.objectValue)
            #expect(output["enabled"] == ["basic"])
            #expect(output["saved"] == ["basic", "network"])
            #expect(output["note"] == .string(TrailMCPToolsets.pinnedNote))
        }

        #expect(await fake.invocations == [.setToolsets([.basic, .network])])
        #expect(await publication.session.enabled == [.basic])
    }

    // MARK: - The session and the saved setting

    @Test("only what changes in the saved setting reaches a session; the rest of what it chose stays")
    func savedSettingReachesTheSession() async throws {
        let publication = Self.publication(enabled: [.basic])

        #expect(try await publication.apply { $0.union([.network]) })
        await publication.follow(TrailToolsetSettings(enabled: [.basic, .logs]))
        #expect(await publication.session.enabled == [.basic, .network, .logs])

        // The same setting again does not bring back what the session turned off.
        #expect(try await publication.apply { $0.subtracting([.logs]) })
        await publication.follow(TrailToolsetSettings(enabled: [.basic, .logs]))
        #expect(await publication.session.enabled == [.basic, .network])

        // The latest change of a toolset wins, whoever made it.
        await publication.follow(TrailToolsetSettings(enabled: [.basic, .network]))
        await publication.follow(TrailToolsetSettings(enabled: [.basic]))
        #expect(await publication.session.enabled == [.basic])
    }

    @Test("changes that run side by side do not undo each other")
    func changesSideBySide() async throws {
        let publication = Self.publication(enabled: [.basic])

        async let network = publication.apply { $0.union([.network]) }
        async let logs = publication.apply { $0.union([.logs]) }

        #expect(try await network)
        #expect(try await logs)
        #expect(await publication.session.enabled == [.basic, .network, .logs])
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

    @Test("an agent turns a toolset on for its session: its tools appear and nothing is saved", .timeLimit(.minutes(1)))
    func sessionTurnsAToolsetOn() async throws {
        let fake = FakeTrailMCPClient()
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
        _ = try await client.connect(transport: transports.client)

        let context: RequestContext<CallTool.Result> = try await client.send(
            CallTool.request(.init(name: "set_toolsets", arguments: ["enable": ["network"]]))
        )
        let result = try await context.value
        for await _ in changes { break }

        #expect(result.structuredContent?.objectValue?["enabled"] == ["basic", "network"])
        let names = Set(try await client.listTools().tools.map(\.name))
        #expect(names == Set(TrailToolset.basic.toolNames + TrailToolset.network.toolNames))
        #expect(await fake.invocations.isEmpty)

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

    private static func publication(
        selection: TrailMCPToolSelection = .default,
        enabled: Set<TrailToolset>
    ) -> TrailMCPToolPublication {
        TrailMCPToolPublication(catalog: catalog(), selection: selection, enabled: enabled)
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
