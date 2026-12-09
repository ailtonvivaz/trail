import MCP
import TrailClient

/// `delete_device`: Trail turns a virtual device off when it is on and deletes it from the host
/// (`trail devices delete <device>`). The device is named explicitly: deleting never falls back to a
/// default device. The tool is one of `TrailMCPHumanInput.confirmedTools`, so the handler runs only
/// after the person agreed and never sees `confirm`.
enum DeviceDeleteTool {
    static let name = "delete_device"

    static func definitions(client: any TrailMCPClient) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: name,
                    title: "Delete a device",
                    description: "Turns a simulator or emulator off if it is on, then deletes it with its apps and data. Irreversible. Refused for a physical device (invalid_argument), while another Trail holds it (device_in_use) and while an agent or command works on it (device_in_use_by_this_trail). Needs the user's yes.",
                    inputSchema: TrailMCPSchema.rootObject(
                        properties: ["deviceId": TrailMCPToolSupport.deviceIDSchema],
                        required: ["deviceId"]
                    ),
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Delete a device",
                        destructive: true,
                        idempotent: false
                    ),
                    outputSchema: TrailMCPSchema.rootObject(
                        properties: [
                            "deviceID": TrailMCPSchema.string(),
                            "metadata": TrailMCPCommonSchemas.responseMetadata,
                        ],
                        required: ["deviceID", "metadata"]
                    )
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        Arguments.self,
                        from: arguments,
                        allowedKeys: ["deviceId"]
                    )
                    let receipt = try await client.deleteDevice(deviceID: decoded.deviceID)
                    return try TrailMCPResult.success(
                        text: "Deleted \(receipt.deviceID).",
                        output: receipt
                    )
                }
            )
        ]
    }

    private struct Arguments: Decodable, Sendable {
        let deviceID: String

        private enum CodingKeys: String, CodingKey {
            case deviceID = "deviceId"
        }
    }
}
