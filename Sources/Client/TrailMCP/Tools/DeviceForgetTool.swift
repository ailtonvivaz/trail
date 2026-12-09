import MCP
import TrailClient

/// `forget_device`: Trail stops listing a known physical device that is not connected
/// (`trail devices forget <device>`). The device is named explicitly: forgetting never falls back to
/// a default device. The tool is one of `TrailMCPHumanInput.confirmedTools`, so the handler runs only
/// after the person agreed and never sees `confirm`.
enum DeviceForgetTool {
    static let name = "forget_device"

    static func definitions(client: any TrailMCPClient) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: name,
                    title: "Forget a device",
                    description: "Forgets a disconnected physical device so Trail stops listing it. Until then list_devices shows it as disconnected; plugged in or paired again, it is listed again. Refused for a simulator or emulator or a connected device (invalid_argument) and while this Trail uses the device (device_in_use_by_this_trail). Needs the user's yes.",
                    inputSchema: TrailMCPSchema.rootObject(
                        properties: ["deviceId": TrailMCPToolSupport.deviceIDSchema],
                        required: ["deviceId"]
                    ),
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Forget a device",
                        destructive: true,
                        idempotent: true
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
                    let receipt = try await client.forgetDevice(deviceID: decoded.deviceID)
                    return try TrailMCPResult.success(
                        text: "Forgot \(receipt.deviceID).",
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
