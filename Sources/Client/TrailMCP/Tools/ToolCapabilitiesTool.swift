import MCP
import TrailClient
import TrailLogging

enum ToolCapabilitiesTool {
    private static let name = "list_capabilities"
    private static let logger = TrailLogger(.mcp, "capabilities")

    private struct Arguments: Decodable, Sendable {
        let deviceID: String?

        private enum CodingKeys: String, CodingKey {
            case deviceID = "deviceId"
        }
    }

    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: name,
                    title: "List Capabilities",
                    description:
                        "Reports the finite TrailTools operations available for a selected device, and which toolsets (groups of tools) are on or off, with how to turn one on (set_toolsets).",
                    inputSchema: TrailMCPSchema.rootObject(
                        properties: TrailMCPToolSupport.inputProperties()
                    ),
                    annotations: TrailMCPToolSupport.readOnlyAnnotations(
                        title: "List Capabilities"
                    ),
                    outputSchema: ToolCapabilitiesSchema.output
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        Arguments.self,
                        from: arguments,
                        allowedKeys: ["deviceId"]
                    )
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )
                    let report = try await client.toolCapabilities(deviceID: deviceID)
                    let toolsets = await sessionToolsets(client)
                    let toolsetsText = toolsets.map { "; toolsets off: \(offList($0.enabled))" } ?? ""
                    return try TrailMCPResult.success(
                        text:
                            "Trail reported \(report.capabilities.count) tool capabilities for \(report.deviceID)\(toolsetsText).",
                        output: try withToolsets(report, toolsets)
                    )
                }
            )
        ]
    }

    /// The session's toolsets; outside a session, the saved setting. The capability report does not
    /// depend on them: a daemon that cannot answer (older, or a wire without toolsets) leaves them out.
    private static func sessionToolsets(_ client: any TrailMCPClient) async -> TrailMCPSessionToolsets? {
        do {
            return try await ToolsetsTool.sessionToolsets(client)
        } catch {
            logger.debug(
                "list_capabilities could not read the toolsets; reporting without them",
                ["error": .error(error)]
            )
            return nil
        }
    }

    private static func offList(_ enabled: Set<TrailToolset>) -> String {
        let off = TrailToolset.allCases.filter { !enabled.contains($0) }.map(\.rawValue)
        return off.isEmpty ? "none" : off.joined(separator: ", ")
    }

    /// The device's capability report with the toolsets beside it: `toolsets` (id, enabled, summary)
    /// and the same how-to-enable sentence as the server instructions.
    private static func withToolsets(
        _ report: ToolCapabilityReport,
        _ toolsets: TrailMCPSessionToolsets?
    ) throws -> Value {
        let encoded = try TrailMCPResult.isoDated(report)
        guard let toolsets, case .object(var fields) = encoded else { return encoded }
        fields["toolsets"] = .array(TrailToolset.allCases.map { toolset in
            .object([
                "id": .string(toolset.rawValue),
                "enabled": .bool(toolsets.enabled.contains(toolset)),
                "summary": .string(toolset.summary),
            ])
        })
        fields["howToEnable"] = .string(toolsets.pinned ? TrailMCPToolsets.pinnedNote : TrailMCPToolsets.howToEnable)
        return .object(fields)
    }
}

private enum ToolCapabilitiesSchema {
    static let output = TrailMCPSchema.rootObject(
        properties: [
            "providerId": TrailMCPSchema.string(),
            "deviceId": TrailMCPSchema.string(),
            "sessionId": TrailMCPSchema.string(),
            "generation": TrailMCPSchema.integer(minimum: 0),
            "capabilities": TrailMCPSchema.array(items: capability),
            "metadata": TrailMCPCommonSchemas.responseMetadata,
            "toolsets": TrailMCPSchema.array(items: TrailMCPSchema.object(
                properties: [
                    "id": TrailMCPSchema.string(enum: TrailToolset.allCases.map(\.rawValue)),
                    "enabled": TrailMCPSchema.boolean(),
                    "summary": TrailMCPSchema.string(),
                ],
                required: ["id", "enabled", "summary"]
            )),
            "howToEnable": TrailMCPSchema.string(),
        ],
        required: [
            "providerId",
            "deviceId",
            "sessionId",
            "generation",
            "capabilities",
            "metadata",
        ]
    )

    private static let capability = TrailMCPSchema.object(
        properties: [
            "capabilityId": TrailMCPSchema.string(
                enum: ToolCapabilityID.allCases.map(\.rawValue)
            ),
            "status": status,
            "operations": TrailMCPSchema.array(items: operation),
            "diagnostic": safeDiagnostic,
        ],
        required: ["capabilityId", "status", "operations"]
    )

    private static let operation = TrailMCPSchema.object(
        properties: [
            "operationId": TrailMCPSchema.string(),
            "status": status,
            "diagnostic": safeDiagnostic,
        ],
        required: ["operationId", "status"]
    )

    private static let status = TrailMCPSchema.string(
        enum: [
            ToolCapabilityStatus.ready,
            .degraded,
            .unavailable,
        ].map(\.rawValue)
    )

    private static let safeDiagnostic = TrailMCPSchema.object(
        properties: [
            "code": TrailMCPSchema.string(),
            "message": TrailMCPSchema.string(),
            "fields": TrailMCPSchema.array(items: errorDetail),
        ],
        required: ["code", "message", "fields"]
    )

    private static let errorDetail = TrailMCPSchema.object(
        properties: [
            "key": TrailMCPSchema.string(),
            "value": TrailMCPSchema.string(),
        ],
        required: ["key", "value"]
    )
}
