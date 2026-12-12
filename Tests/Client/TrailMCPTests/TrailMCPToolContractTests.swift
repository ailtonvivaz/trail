import Foundation
import MCP
import Testing
import TrailClient
import TrailLogging

@testable import TrailMCP

/// What every published tool promises clients, whatever file declares it.
@Suite("TrailMCP published tool contract")
struct TrailMCPToolContractTests {
    /// Tools whose operations include deleting something saved (D2). Classes 1 and 2 of the MCP feature design.
    /// The input verbs (tap, fill, ...) are writes, not
    /// destructive.
    static let destructiveTools: Set<String> = [
        "erase_app",
        "run_scenario",
        "delete_capture",
        "forget_device",
        "delete_device",
        "delete_deep_link",
        "delete_location_place",
        "reset_permissions",
        "restore_simulator_services",
        // revoke forgets a pairing for good.
        "remove_remote_client",
    ]

    /// Tools that are destructive for their effect on other clients or on the device, not for
    /// deleting something saved (F-16): an operation interrupts every other client of the device
    /// or leaves a change on it that Trail does not restore.
    static let interruptingTools: Set<String> = [
        "reset_camera_runtime",
        "release_device",
        "release_device_control",
        "take_over_device",
        "disconnect_device",
        "restart_adb_server",
        "stop_device",
        "cancel_platform_setup",
        "set_clipboard",
        "disable_remote_access",
        "set_accessibility_settings",
        "restart_accessibility_service",
        "set_regional_settings",
    ]

    @Test("Running a Scenario advertises data erasure and accepts per-run confirmation")
    func scenarioConfirmation() throws {
        let report = try TrailMCPCatalogReport.make(selection: .init(includesAll: true))
        print("Catalog \(report.visibleBytes) visible, \(report.outputSchemaBytes) output, \(report.alwaysLoadVisibleBytes) always loaded")
        let tool = try #require(catalog().first { $0.tool.name == "run_scenario" }?.tool)
        #expect(tool.annotations.destructiveHint == true)
        #expect(tool.description?.contains("clearData") == true)
        #expect(TrailMCPHumanInput.daemonConfirmedTools.contains(tool.name))
    }

    @Test("every tool states all four hints on purpose")
    func annotationsAreExplicit() {
        for definition in catalog() {
            let annotations = definition.tool.annotations
            let name = definition.tool.name
            #expect(annotations.readOnlyHint != nil, "\(name) readOnlyHint")
            #expect(annotations.destructiveHint != nil, "\(name) destructiveHint")
            #expect(annotations.idempotentHint != nil, "\(name) idempotentHint")
            #expect(annotations.openWorldHint == false, "\(name) acts on a local device")
        }
    }

    @Test("a read-only tool never deletes, and only the approved tools are destructive")
    func destructiveToolsAreTheApprovedOnes() {
        let definitions = catalog()
        for definition in definitions {
            let annotations = definition.tool.annotations
            if annotations.readOnlyHint == true {
                #expect(annotations.destructiveHint == false, "\(definition.tool.name)")
            }
        }
        let destructive = Set(
            definitions.filter { $0.tool.annotations.destructiveHint == true }.map(\.tool.name)
        )
        #expect(destructive == Self.destructiveTools.union(Self.interruptingTools))
    }

    @Test("every reading tool is read-only")
    func readingToolsAreReadOnly() {
        let readingPrefixes = ["get_", "list_", "probe_", "wait_for_"]
        let readingNames: Set<String> = ["snapshot", "take_screenshot"]
        for definition in catalog() {
            let name = definition.tool.name
            guard readingNames.contains(name) || readingPrefixes.contains(where: name.hasPrefix) else { continue }
            #expect(definition.tool.annotations.readOnlyHint == true, "\(name)")
        }
    }

    @Test("descriptions and instructions fit what clients show the model")
    func descriptionsFitClientLimits() {
        // Claude Code cuts a description loaded upfront, and the server instructions, at 4,096
        // characters; the model never sees the rest.
        for definition in catalog() {
            let length = definition.tool.description?.count ?? 0
            #expect(length > 0, "\(definition.tool.name) has no description")
            #expect(length <= 4_096, "\(definition.tool.name) description is \(length) characters")
        }
        #expect(TrailMCPServer.instructions.count <= 4_096)
    }

    @Test("only the six core loop tools ask Claude Code to load them upfront")
    func driveLoopLoadsUpfront() {
        for definition in catalog() {
            let alwaysLoad = definition.tool._meta?[TrailMCPToolCatalog.alwaysLoadMetadataKey]
            if TrailMCPToolCatalog.alwaysLoadToolNames.contains(definition.tool.name) {
                #expect(alwaysLoad == .bool(true), "\(definition.tool.name)")
            } else {
                #expect(alwaysLoad == nil, "\(definition.tool.name)")
            }
        }
    }

    private func catalog() -> [TrailMCPToolDefinition] {
        TrailMCPToolCatalog.current(
            client: FakeTrailMCPClient(),
            environmentDeviceID: nil,
            logger: TrailLogger(.mcp, "tests")
        )
    }
}

@Suite("TrailMCP tool splitter")
struct TrailMCPToolSplitterTests {
    private static let source = TrailMCPToolDefinition(
        tool: Tool(
            name: "trail_sample",
            description: "Sample.",
            inputSchema: TrailMCPSchema.rootOneOf([
                branch("read"),
                branch("write", properties: ["text": TrailMCPSchema.string()], required: ["text"]),
                branch("erase"),
            ]),
            annotations: nil,
            outputSchema: TrailMCPSchema.rootObject()
        ),
        handler: { arguments in
            CallTool.Result(content: [.text(text: "\(arguments["operation"] ?? .null)", annotations: nil, _meta: nil)])
        }
    )

    private static func branch(
        _ operation: String,
        properties: [String: Value] = [:],
        required: [String] = []
    ) -> Value {
        TrailMCPSchema.object(
            properties: ["operation": TrailMCPSchema.constantString(operation)]
                .merging(properties) { _, replacement in replacement },
            required: ["operation"] + required
        )
    }

    private static func splits() -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
            source,
            into: [
                .readOnly(name: "trail_sample_info", title: "Read", description: "Reads.", operations: ["read"]),
                .mutating(
                    name: "trail_sample",
                    title: "Change",
                    description: "Changes.",
                    operations: ["write", "erase"],
                    destructive: true,
                    idempotent: false
                ),
            ]
        )
    }

    @Test("each split publishes only its own branches")
    func projectsBranches() throws {
        let definitions = Self.splits()
        #expect(definitions.map(\.tool.name) == ["trail_sample_info", "trail_sample"])

        let info = try #require(definitions[0].tool.inputSchema.objectValue)
        // One operation: the branch becomes the root and the operation may be omitted.
        #expect(info["oneOf"] == nil)
        #expect(info["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(info["required"]?.arrayValue?.contains("operation") != true)

        let change = try #require(definitions[1].tool.inputSchema.objectValue?["oneOf"]?.arrayValue)
        #expect(TrailMCPToolSplitter.operations(in: definitions[1].tool.inputSchema, discriminator: "operation") == ["write", "erase"])
        #expect(change.count == 2)
        #expect(definitions[0].tool.annotations.readOnlyHint == true)
        #expect(definitions[1].tool.annotations.destructiveHint == true)
    }

    @Test("a single-operation split fills the operation; others reject operations they do not own")
    func guardsOperations() async throws {
        let definitions = Self.splits()
        let filled = try await definitions[0].handler([:])
        #expect(filled.content == [.text(text: "read", annotations: nil, _meta: nil)])

        await #expect(
            throws: TrailMCPArgumentError(message: "trail_sample operation must be one of: write, erase.")
        ) {
            _ = try await definitions[1].handler(["operation": "read"])
        }
        await #expect(
            throws: TrailMCPArgumentError(message: "trail_sample_info operation must be one of: read.")
        ) {
            _ = try await definitions[0].handler(["operation": "erase"])
        }
    }

    @Test("a flat schema narrows its enum and drops the properties a split names")
    func projectsFlatSchema() throws {
        let flat = TrailMCPSchema.rootObject(
            properties: [
                "action": TrailMCPSchema.string(enum: ["list", "show", "delete"]),
                "captureIds": TrailMCPSchema.array(items: TrailMCPSchema.string()),
                "kind": TrailMCPSchema.string(),
            ],
            required: ["action"]
        )
        let projected = try #require(
            TrailMCPToolSplitter.projectedSchema(
                flat,
                discriminator: "action",
                operations: ["delete"],
                removedProperties: ["kind"]
            ).objectValue
        )
        let properties = try #require(projected["properties"]?.objectValue)
        #expect(properties["kind"] == nil)
        #expect(properties["action"]?.objectValue?["const"] == .string("delete"))
        #expect(projected["required"] == .array([]))
    }
}
