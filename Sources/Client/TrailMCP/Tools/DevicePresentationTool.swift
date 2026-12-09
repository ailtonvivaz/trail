import MCP
import TrailClient

enum DevicePresentationTool {
    private static let toolName = "show_device"

    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: toolName,
                    title: "Show Device",
                    description: "Opens the device in Xcode 26's Simulator so a person can watch it on the host. Xcode 27 dropped Simulator and this fails there; Trail's own mirror is how a device is watched. Trail never opens Simulator on its own, and Trail input keeps working while it is open. This shows a device, it does not start one.",
                    inputSchema: inputSchema,
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Show Device",
                        destructive: false,
                        idempotent: true
                    ),
                    outputSchema: outputSchema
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
                    let result = try await client.presentDevice(deviceID: deviceID)
                    return try TrailMCPResult.success(
                        text: "Opened \(result.deviceID) in Simulator.",
                        output: Output(result)
                    )
                }
            )
        ]
    }

    private struct Arguments: Decodable, Sendable {
        let deviceID: String?

        private enum CodingKeys: String, CodingKey {
            case deviceID = "deviceId"
        }
    }

    private struct Output: Codable, Sendable {
        let deviceId: String
        let metadata: ResponseMetadata

        init(_ result: DevicePresentationResult) {
            deviceId = result.deviceID
            metadata = result.metadata
        }
    }

    private static var inputSchema: Value {
        TrailMCPSchema.rootObject(properties: TrailMCPToolSupport.inputProperties())
    }

    private static var outputSchema: Value {
        TrailMCPSchema.rootObject(
            properties: [
                "deviceId": TrailMCPSchema.string(),
                "metadata": TrailMCPCommonSchemas.responseMetadata,
            ],
            required: ["deviceId", "metadata"]
        )
    }
}
