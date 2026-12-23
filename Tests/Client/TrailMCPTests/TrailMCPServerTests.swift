import Foundation
import MCP
import Testing
import TrailLogging
import Synchronization
import TrailClient
import TrailInstallation

@testable import TrailMCP

@Suite("TrailMCP server")
struct TrailMCPServerTests {
    @Test("serves the Trail skill as resources for the model")
    func servesSkillResources() async throws {
        let (listed, skill, recovery) = try await withConnectedServer { _, client in
            let listed = try await client.listResources()
            let skill = try await client.readResource(uri: "skill://trail/SKILL.md")
            let recovery = try await client.readResource(uri: "skill://trail/references/recovery.md")
            return (listed, skill, recovery)
        }

        #expect(listed.resources.map(\.uri) == TrailSkill.files().map(\.uri))
        #expect(listed.resources.allSatisfy { $0.mimeType == "text/markdown" })
        #expect(listed.resources.allSatisfy { $0.annotations?.audience == [.assistant] })
        #expect(listed.resources.first?.name == "trail")
        for (resource, file) in zip(listed.resources, TrailSkill.files()) {
            if let description = file.skillDescription {
                #expect(resource.description == description)
            }
        }
        #expect(skill.first?.text == TrailSkill.markdown(topic: nil))
        #expect(recovery.first?.text == TrailSkill.markdown(topic: "recovery"))
        #expect(recovery.first?.mimeType == "text/markdown")
    }

    @Test("an unknown resource returns invalid params")
    func unknownResource() async throws {
        try await withConnectedServer { _, client in
            let uri = "skill://trail/nope.md"
            await #expect(throws: MCPError.invalidParams("Unknown resource: \(uri)")) {
                _ = try await client.readResource(uri: uri)
            }
        }
    }

    /// The exact tool names over the wire are pinned once, in `TrailMCPProtocolConformanceTests`
    /// (`initializationAndCatalog`): `tools/list` over the in-memory transport costs seconds in a debug
    /// build, so the catalog's determinism is proved on the catalog itself.
    @Test("builds the same catalog every time")
    func listsFinalCatalog() {
        func tools() -> [Tool] {
            TrailMCPToolCatalog.current(
                client: FakeTrailMCPClient(),
                environmentDeviceID: nil,
                logger: TrailLogger(.mcp, "tests")
            ).map(\.tool)
        }

        let first = tools()
        #expect(first.count == 145)
        #expect(first == tools())
    }

    @Test("rejects cursors because the catalog is intentionally unpaginated")
    func rejectsCursor() async throws {
        try await withConnectedServer { _, client in
            do {
                _ = try await client.listTools(cursor: "not-issued-by-trail")
                Issue.record("An arbitrary tools/list cursor unexpectedly succeeded.")
            } catch let error as MCPError {
                #expect(error.code == -32_602)
            }
        }
    }

    @Test("all negotiated 2025 tool schemas declare object roots")
    func schemaRootsAreObjects() {
        let definitions = TrailMCPToolCatalog.current(
            client: FakeTrailMCPClient(),
            environmentDeviceID: nil,
            logger: TrailLogger(.mcp, "tests")
        )

        for definition in definitions {
            #expect(
                definition.tool.inputSchema.rootType == "object",
                "Invalid input root for \(definition.tool.name)"
            )
            if let outputSchema = definition.tool.outputSchema {
                #expect(
                    outputSchema.rootType == "object",
                    "Invalid output root for \(definition.tool.name)"
                )
            }
        }
    }

    @Test("keeps the Runtime R1-R5 catalog at eleven tools")
    func runtimeR1R5CatalogRemainsFrozen() {
        let names = TrailMCPToolCatalog.runtimeR1R5(
            client: FakeTrailMCPClient(),
            environmentDeviceID: nil,
            logger: TrailLogger(.mcp, "tests")
        ).map(\.tool.name)

        #expect(
            names == [
                "list_devices",
                "start_device",
                "stop_device",
                "get_device_model",
                "list_sessions",
                "probe_session",
                "get_screen",
                "take_screenshot",
                "snapshot",
                "tap",
                "double_tap",
                "long_press",
                "swipe",
                "drag",
                "pinch",
                "type_text",
                "fill",
                "clear_text",
                "press_key",
                "press_button",
                "go_home",
                "go_back",
                "open_app_switcher",
                "shake",
                "wait_for_screen_change",
                "wait_for_settled",
                "wait_for_element",
                "run_batch",
                "get_batch",
                "assert_element",
                "probe_stream",
            ])
    }

    private static let catalogOrder = TrailMCPToolCatalog.current(
        client: FakeTrailMCPClient(),
        environmentDeviceID: nil,
        logger: TrailLogger(.mcp, "tests")
    ).map(\.tool.name)

    @Test("a toolset publishes its tools next to the basic ones, in catalog order", arguments: TrailToolset.allCases)
    func toolsetCatalog(toolset: TrailToolset) throws {
        let definitions = try TrailMCPToolCatalog.selected(
            client: FakeTrailMCPClient(),
            environmentDeviceID: nil,
            selection: .init(toolsets: [toolset]),
            logger: TrailLogger(.mcp, "tests")
        )
        let expected = Set(TrailToolset.basic.toolNames).union(toolset.toolNames)
        #expect(definitions.map(\.tool.name) == Self.catalogOrder.filter(expected.contains))
        #expect(Set(definitions.map(\.tool.name)) == expected)
    }

    @Test("no toolset flag publishes basic only, and `all` publishes every tool")
    func defaultAndAll() throws {
        func names(_ selection: TrailMCPToolSelection) throws -> [String] {
            try TrailMCPToolCatalog.selected(
                client: FakeTrailMCPClient(),
                environmentDeviceID: nil,
                selection: selection,
                logger: TrailLogger(.mcp, "tests")
            ).map(\.tool.name)
        }

        #expect(Set(try names(.default)) == Set(TrailToolset.basic.toolNames))
        #expect(try names(.init(includesAll: true)).count == 145)
    }

    @Test("toolsets and exact tools compose as a stable union")
    func toolsetAndToolUnion() throws {
        let definitions = try TrailMCPToolCatalog.selected(
            client: FakeTrailMCPClient(),
            environmentDeviceID: nil,
            selection: .init(toolsets: [.network], toolNames: ["get_logs"]),
            logger: TrailLogger(.mcp, "tests")
        )

        #expect(
            Set(definitions.map(\.tool.name))
                == Set(TrailToolset.basic.toolNames + TrailToolset.network.toolNames + ["get_logs"])
        )
    }

    @Test("unknown toolset and tool names fail before server startup")
    func invalidSelection() throws {
        #expect(throws: TrailMCPToolSelectionError.unknownToolset("unknown")) {
            _ = try TrailMCPToolSelection(toolsetNames: ["unknown"])
        }
        let message = TrailMCPToolSelectionError.unknownToolset("unknown").errorDescription ?? ""
        for toolset in TrailToolset.allCases { #expect(message.contains(toolset.rawValue)) }
        #expect(message.contains("all"))
        #expect(throws: TrailMCPToolSelectionError.unknownTool("unknown_tool")) {
            _ = try TrailMCPToolCatalog.selected(
                client: FakeTrailMCPClient(),
                environmentDeviceID: nil,
                selection: .init(toolNames: ["unknown_tool"]),
                logger: TrailLogger(.mcp, "tests")
            )
        }
    }

    @Test("toolset names parse: `all` is every tool, none follows the daemon, basic is always there")
    func toolsetNameParsing() throws {
        #expect(try TrailMCPToolSelection(toolsetNames: []) == .default)
        #expect(TrailMCPToolSelection.default.isPinned == false)
        let all = try TrailMCPToolSelection(toolsetNames: ["all"])
        #expect(all.includesAll && all.isPinned)
        let pinned = try TrailMCPToolSelection(toolsetNames: ["network", "logs"])
        #expect(pinned.toolsets == [.basic, .network, .logs])
        #expect(pinned.isPinned)
    }

    @Test("basic toolset catalog stays inside its budget and materially smaller than all")
    func basicToolsetDefinitionBudget() throws {
        // The yardstick is the same report `trail mcp catalog` prints.
        // What reaches the model differs by client (measured per client): Claude Code shows only name,
        // description and inputSchema, never the outputSchema;
        // Codex also shows the outputSchema, rendered as a TypeScript type (smaller than this JSON).
        // So the visible part and the output schemas are budgeted apart.
        let drive = try TrailMCPCatalogReport.make(selection: .init(toolsets: [.basic]))
        let all = try TrailMCPCatalogReport.make(selection: .init(includesAll: true))

        // One tool per verb, toolsets, six always-load tools.
        // basic: 35 tools, 51 740 bytes visible (each verb carries its own schema), largest scroll
        // 3 490, outputs 79 347, instructions 3 110 (with the line on the toolsets that are off).
        // What Claude Code loads upfront is the always-load set, 13 030 bytes, plus 317 bytes of
        // deferred names. Ceilings are the measure + 5%; the always-load set is the one that counts.
        // Multi-touch (pinch in basic without alwaysLoad, fingers on tap/swipe): basic visible 55 731 bytes,
        // ceiling 58 518; the always-load set is unchanged.
        // Reference targeting (`query.elementId` on the always-load action tools): always-load set 13 771 bytes,
        // ceiling 13 800.
        // Batches (run_batch, get_batch, assert_element in basic without alwaysLoad): basic visible 59 485 bytes
        // (+3 407), ceiling 62 460; outputs 86 268, ceiling 90 582; the always-load set is unchanged.
        // A query written as text on every tool that takes one: largest scroll 3 664 (two queries).
        #expect(drive.alwaysLoadCount == 6)
        #expect(drive.alwaysLoadVisibleBytes < 13_800, "always-load visible: \(drive.alwaysLoadVisibleBytes) bytes")
        #expect(drive.visibleBytes < 62_460, "basic visible: \(drive.visibleBytes) bytes")
        #expect(
            (drive.largestVisibleTool?.visibleBytes ?? 0) < 3_665,
            "largest basic tool: \(String(describing: drive.largestVisibleTool))"
        )
        #expect(drive.instructionsBytes < 3_266, "instructions: \(drive.instructionsBytes) bytes")
        // Output schemas never reach the model in Claude Code; this ceiling only keeps tools/list
        // from bloating on the wire.
        #expect(drive.outputSchemaBytes < 90_582, "basic output schemas: \(drive.outputSchemaBytes) bytes")
        // Every tool's input schema stays under 5 KiB. There is no ceiling on the catalog's tool count:
        // the ceilings are the always-load and basic bytes above, and basic stays at 40 tools or fewer.
        for tool in all.tools {
            #expect(tool.inputSchemaBytes <= 5 * 1024, "\(tool.name) input schema: \(tool.inputSchemaBytes) bytes")
        }
        #expect(drive.toolCount <= 40, "basic tools: \(drive.toolCount)")
        #expect(drive.visibleBytes * 2 < all.visibleBytes)
    }

    @Test("maps exactly 131 finite tool operations to the approved domain schemas")
    func trailToolsOperationMatrix() throws {
        let definitions = TrailMCPToolCatalog.trailTools(
            client: FakeTrailMCPClient(),
            environmentDeviceID: nil
        )
        let expected: [(name: String, operations: [String]?)] = [
            ("list_apps", nil),
            ("get_app", ["context", "icon", "info"]),
            ("launch_app", ["launch", "activate"]),
            ("terminate_app", nil),
            ("install_app", nil),
            ("open_url", nil),
            ("select_app", nil),
            ("erase_app", ["uninstall", "reset", "clear_data"]),
            ("export_app", nil),
            ("get_daemon_status", nil),
            ("get_remote_access", nil),
            ("enable_remote_access", nil),
            ("pair_remote_client", ["open_link", "allow", "resume_nearby"]),
            ("disable_remote_access", nil),
            ("remove_remote_client", ["refuse", "revoke"]),
            ("get_network_sharing", nil),
            ("set_network_sharing", ["enable", "add_domain", "remove_domain", "remove_device"]),
            ("invite_network_sharing_device", nil),
            ("disable_network_sharing", nil),
            ("run_doctor", nil),
            ("export_diagnostics", nil),
            ("get_quit_settings", nil),
            ("set_quit_settings", nil),
            ("get_capture_settings", nil),
            ("set_capture_settings", nil),
            ("get_platform_setup", nil),
            ("start_platform_setup", nil),
            ("cancel_platform_setup", nil),
            ("list_capabilities", nil),
            ("list_toolsets", nil),
            ("set_toolsets", nil),
            ("get_logs", nil),
            ("export_logs", nil),
            ("sample_performance", nil),
            ("get_app_data", ["sources", "content", "table"]),
            ("list_deep_links", nil),
            ("save_deep_link", nil),
            ("delete_deep_link", nil),
            ("get_accessibility_tree", ["tree", "hit_test"]),
            ("get_accessibility_settings", nil),
            ("set_accessibility_settings", ["apply_setting", "restore_settings"]),
            ("restart_accessibility_service", nil),
            ("get_location", ["current", "search", "places", "trip"]),
            ("set_location", ["set", "clear"]),
            ("save_location_place", nil),
            ("delete_location_place", nil),
            ("control_location_trip", ["start", "pause", "resume", "stop", "configure"]),
            ("list_permissions", nil),
            ("set_permission", nil),
            ("reset_permissions", nil),
            ("get_simulator_services", ["catalog", "get", "measure"]),
            ("set_simulator_services", ["enable", "disable", "slim_now", "cancel_home_layout_change", "enable_all", "disable_all"]),
            ("restore_simulator_services", ["restore_stock", "reset", "clear_apple_widgets", "restore_home_layout"]),
            ("get_biometrics", ["prompt", "enrollment"]),
            ("set_biometric_enrollment", nil),
            ("respond_biometric_prompt", nil),
            ("get_screen_reader", ["status", "read"]),
            ("set_screen_reader", ["set", "rate", "captionPanel"]),
            ("perform_screen_reader_action", ["do", "move"]),
            ("get_clipboard", nil),
            ("set_clipboard", nil),
            ("get_scenario", ["validate", "read", "schema"]),
            ("run_scenario", nil),
            ("cancel_scenario", nil),
            ("get_regional_settings", nil),
            ("set_regional_settings", nil),
            ("get_network_proxy", nil),
            ("set_network_proxy", ["configure", "clear"]),
            ("get_network_traffic", nil),
            ("set_network_traffic", ["start", "stop"]),
            ("list_network_flows", ["list", "detail", "schema"]),
            ("get_network_condition", nil),
            ("set_network_condition", ["apply", "clear", "reconcile"]),
            ("export_network_flows", ["body", "har"]),
            ("get_react_native", nil),
            ("connect_react_native", nil),
            ("get_camera", ["describe", "runtime_health", "preview", "codes", "host_cameras"]),
            ("set_camera_source", ["set_source", "clear"]),
            ("reset_camera_runtime", ["restart_runtime", "release_runtime"]),
            ("confirm_camera_active", nil),
            ("get_microphone", nil),
            ("set_microphone", nil),
            ("get_sound_output", nil),
            ("set_sound_output", nil),
            ("list_microphone_presets", nil),
            ("save_microphone_preset", nil),
            ("delete_microphone_preset", nil),
            ("wait_for_state_change", nil),
        ]

        #expect(definitions.map(\.tool.name) == expected.map { $0.name })

        var variantCount = 0
        for (definition, contract) in zip(definitions, expected) {
            let operations = try operationConstants(in: definition.tool.inputSchema)
            if let expectedOperations = contract.operations {
                let actualOperations = try #require(operations)
                #expect(
                    actualOperations == expectedOperations,
                    "Unexpected operations for \(definition.tool.name): \(actualOperations)"
                )
                variantCount += actualOperations.count
            } else {
                #expect(
                    operations == nil,
                    "Single-operation tool \(definition.tool.name) must not expose oneOf."
                )
                variantCount += 1
            }
        }

        // 86 before run_doctor (one read-only operation); 90 with app info, export and
        // clear_data (1.71); 91 with export_diagnostics; 97 with the six screen reader operations (1.73);
        // 98 with the state-change wait (1.74); 100 with the regional settings read and write (1.76);
        // 105 with the five Scenario operations (1.83); 106 with export_logs;
        // 107 with restart_accessibility_service (1.90); 108 with the quit settings (1.96);
        // 112 with remote access (status, disable, refuse, revoke); 113 with the screen
        // reader's speech rate; 115 with list_toolsets and set_toolsets; 116 with the platform setup read; 118 with its start and cancel; 120 with the location
        // trip, search and place operations (get/set/save/delete/control split); 122 with get/set_capture_settings;
        // 124 with network sharing (status, disable); 125 with the reader's caption panel; 130 with the microphone
        // and its presets; 141 with remote access enable and pairing and network sharing changes and invitations.
        #expect(variantCount == 141)
    }

    @Test("the daemon notice rides _meta once, on success and on failure, never in the structure")
    func daemonNoticeRidesMeta() async throws {
        struct Output: Codable { let ok: Bool }
        let fail = Mutex(false)
        let definition = TrailMCPToolDefinition(
            tool: Tool(name: "trail_notice_test", description: "Notice probe.", inputSchema: TrailMCPSchema.rootObject()),
            handler: { _ in
                if fail.withLock({ $0 }) { throw TrailClientError(code: .capabilityUnavailable, message: "no") }
                return try TrailMCPResult.success(text: "ok", output: Output(ok: true))
            }
        )
        let fake = FakeTrailMCPClient()
        fake.pendingDaemonNotice.withLock { $0 = .newerDaemon }
        let transports = await InMemoryTransport.createConnectedPair()
        let server = TrailMCPServer(definitions: [definition], stateClient: fake, version: "test")
        let client = Client(name: "trail-mcp-tests", version: "test", configuration: .strict)
        try await server.start(transport: transports.server)
        _ = try await client.connect(transport: transports.client)

        func call() async throws -> CallTool.Result {
            let context: RequestContext<CallTool.Result> = try await client.send(
                CallTool.request(.init(name: "trail_notice_test", arguments: [:]))
            )
            return try await context.value
        }

        let first = try await call()
        let notice = first._meta?.fields[TrailMCPServer.daemonNoticeMetadataKey]
        #expect(notice == .object([
            "code": .string("newer_daemon"),
            "message": .string(DaemonCoexistence.Notice.newerDaemon.message),
        ]))
        #expect(first.structuredContent == .object(["ok": .bool(true)]))

        let second = try await call()
        #expect(second._meta?.fields[TrailMCPServer.daemonNoticeMetadataKey] == nil)

        fake.pendingDaemonNotice.withLock { $0 = .sameVersionOtherBuild }
        fail.withLock { $0 = true }
        let failed = try await call()
        #expect(failed.isError == true)
        #expect(failed._meta?.fields[TrailMCPServer.daemonNoticeMetadataKey] != nil)

        await client.disconnect()
        await server.stop()
        await server.waitUntilCompleted()
    }

    private func withConnectedServer<Result: Sendable>(
        operation: (Initialize.Result, Client) async throws -> Result
    ) async throws -> Result {
        let transports = await InMemoryTransport.createConnectedPair()
        let trailClient = TrailClient(
            clientKind: .test,
            clientInstanceID: "mcp-server-test"
        )
        let server = TrailMCPServer(
            client: trailClient,
            environmentDeviceID: nil,
            version: "test"
        )
        let client = Client(name: "trail-mcp-tests", version: "test", configuration: .strict)

        try await server.start(transport: transports.server)
        do {
            let initialized = try await client.connect(transport: transports.client)
            let result = try await operation(initialized, client)
            await client.disconnect()
            await server.stop()
            await server.waitUntilCompleted()
            return result
        } catch {
            await client.disconnect()
            await server.stop()
            await server.waitUntilCompleted()
            throw error
        }
    }
}

private extension Value {
    var rootType: String? {
        guard case .object(let fields) = self,
              case .string(let type)? = fields["type"]
        else { return nil }
        return type
    }
}

private enum TrailToolsCatalogContractError: Error {
    case malformedOperationVariant
}

private func operationConstants(in schema: Value) throws -> [String]? {
    guard case .object(let root) = schema,
        let oneOf = root["oneOf"]
    else { return nil }
    guard case .array(let variants) = oneOf else {
        throw TrailToolsCatalogContractError.malformedOperationVariant
    }

    return try variants.map { variant in
        guard case .object(let variantSchema) = variant,
            case .object(let properties)? = variantSchema["properties"],
            case .object(let operation)? = properties["operation"],
            case .string(let constant)? = operation["const"]
        else {
            throw TrailToolsCatalogContractError.malformedOperationVariant
        }
        return constant
    }
}
