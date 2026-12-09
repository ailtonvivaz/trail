import MCP
import TrailClient

enum RotateTool {
    private static let toolName = "rotate_device"

    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: toolName,
                    title: "Rotate Device",
                    description: "Holds the device in a physical orientation: portrait, portraitUpsideDown, landscapeLeft (top turned left) or landscapeRight. One contract for every device, foldable or not, headless as Device Hub's orientation picker. Returns once the device took the turn; the guest redraws for it and an app that keeps one orientation stays as it is. The screen geometry reports the turn a moment later, so snapshots and refs taken before it are stale.",
                    inputSchema: inputSchema,
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Rotate Device",
                        destructive: false,
                        idempotent: true
                    ),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        Arguments.self,
                        from: arguments,
                        allowedKeys: ["deviceId", "orientation"]
                    )
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )
                    let result = try await client.changeDeviceOrientation(
                        deviceID: deviceID,
                        orientation: decoded.orientation
                    )
                    return try TrailMCPResult.success(
                        text: "Held \(result.orientation.rawValue).",
                        output: Output(result)
                    )
                }
            )
        ]
    }

    private struct Arguments: Decodable, Sendable {
        let deviceID: String?
        let orientation: DevicePhysicalOrientation

        private enum CodingKeys: String, CodingKey {
            case orientation
            case deviceID = "deviceId"
        }
    }

    private struct Output: Codable, Sendable {
        let deviceId: String
        let sessionId: String
        let generation: UInt64
        let sequence: UInt64
        let orientation: DevicePhysicalOrientation
        let durationMilliseconds: Int
        let metadata: ResponseMetadata

        init(_ result: DeviceOrientationChangeResult) {
            deviceId = result.deviceID
            sessionId = result.sessionID
            generation = result.generation
            sequence = result.sequence
            orientation = result.orientation
            durationMilliseconds = result.durationMilliseconds
            metadata = result.metadata
        }
    }

    private static let heldOrientations = ["portrait", "portraitUpsideDown", "landscapeLeft", "landscapeRight"]

    private static var inputSchema: Value {
        TrailMCPSchema.rootObject(
            properties: TrailMCPToolSupport.inputProperties([
                "orientation": TrailMCPSchema.string(enum: heldOrientations)
            ]),
            required: ["orientation"]
        )
    }

    private static var outputSchema: Value {
        TrailMCPSchema.rootObject(
            properties: [
                "deviceId": TrailMCPSchema.string(),
                "sessionId": TrailMCPSchema.string(),
                "generation": TrailMCPSchema.integer(minimum: 1),
                "sequence": TrailMCPSchema.integer(minimum: 1),
                "orientation": TrailMCPSchema.string(enum: heldOrientations),
                "durationMilliseconds": TrailMCPSchema.integer(minimum: 0),
                "metadata": TrailMCPCommonSchemas.responseMetadata,
            ],
            required: ["deviceId", "sessionId", "generation", "sequence", "orientation", "durationMilliseconds", "metadata"]
        )
    }
}
