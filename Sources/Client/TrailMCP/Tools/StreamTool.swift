import TrailLogging
import MCP
import TrailClient

enum StreamTool {
    private struct Arguments: Decodable, Sendable {
        let deviceID: String?

        private enum CodingKeys: String, CodingKey {
            case deviceID = "deviceId"
        }
    }

    private struct Output: Codable, Sendable {
        let streamID: String
        let deviceID: String
        let sessionID: String
        let generation: UInt64
        let reconnected: Bool

        init(opened: ScreenStreamOpened) {
            self.streamID = opened.streamID
            self.deviceID = opened.deviceID
            self.sessionID = opened.sessionID
            self.generation = opened.generation
            self.reconnected = opened.reconnected
        }

        private enum CodingKeys: String, CodingKey {
            case streamID = "streamId"
            case deviceID = "deviceId"
            case sessionID = "sessionId"
            case generation
            case reconnected
        }
    }

    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?,
        logger: TrailLogger = TrailLogger(.mcp, "stream")
    ) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "probe_stream",
                    title: "Probe Stream",
                    description: "Open and immediately close a Trail screen stream to verify Runtime R5 availability.",
                    inputSchema: TrailMCPSchema.rootObject(
                        properties: [
                            "deviceId": TrailMCPSchema.string(
                                description: "Device selector: canonical ID, short reference, exact name, or unique platform. Uses TRAIL_DEVICE or automatic selection when omitted."
                            )
                        ]
                    ),
                    annotations: .init(
                        readOnlyHint: true,
                        destructiveHint: false,
                        idempotentHint: true,
                        openWorldHint: false
                    ),
                    outputSchema: TrailMCPSchema.rootObject(
                        properties: [
                            "streamId": TrailMCPSchema.string(),
                            "deviceId": TrailMCPSchema.string(),
                            "sessionId": TrailMCPSchema.string(),
                            "generation": TrailMCPSchema.integer(minimum: 0),
                            "reconnected": TrailMCPSchema.boolean(),
                        ],
                        required: [
                            "streamId",
                            "deviceId",
                            "sessionId",
                            "generation",
                            "reconnected",
                        ]
                    )
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        Arguments.self,
                        from: arguments,
                        allowedKeys: ["deviceId"]
                    )
                    let deviceID = try client.deviceSelector(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID
                    )
                    let stream = try await client.openScreenStreamProbe(deviceID: deviceID)
                    let opened = stream.opened

                    let operation: Result<Output, any Error>
                    do {
                        try Task.checkCancellation()
                        operation = .success(Output(opened: opened))
                    } catch {
                        operation = .failure(error)
                    }

                    do {
                        try await stream.close()
                    } catch {
                        logger.debug(
                            "Trail MCP screen stream close failed",
                            [
                                "tool": .public("probe_stream"),
                                "device": .id(opened.deviceID),
                                "stream": .id(opened.streamID),
                                "error.type": .type(of: error),
                            ]
                        )
                        if case let .failure(primaryError) = operation {
                            throw primaryError
                        }
                        throw error
                    }

                    switch operation {
                    case let .success(output):
                        return try TrailMCPResult.success(
                            text: "Screen stream opened and closed.",
                            output: output
                        )
                    case let .failure(error):
                        throw error
                    }
                }
            )
        ]
    }
}
