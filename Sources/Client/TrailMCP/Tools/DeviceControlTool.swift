import MCP
import TrailClient

/// `get_device_control` and `release_device_control`: inspect which agent currently holds exclusive
/// control of a device, or clear that reservation immediately (the MCP twin of Take Over in the
/// apps and `trail devices control release`).
enum DeviceControlTool {
    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        [
            getDefinition(client: client, environmentDeviceID: environmentDeviceID),
            releaseDefinition(client: client, environmentDeviceID: environmentDeviceID),
        ]
    }

    private struct Arguments: Decodable, Sendable {
        let deviceID: String?

        private enum CodingKeys: String, CodingKey {
            case deviceID = "deviceId"
        }
    }

    private static let controllerSchema = TrailMCPSchema.object(
        properties: [
            "client": TrailMCPSchema.object(
                properties: [
                    "kind": TrailMCPSchema.string(),
                    "instanceId": TrailMCPSchema.string(),
                    "name": TrailMCPSchema.string(),
                ],
                required: ["kind", "instanceId"]
            ),
            "active": TrailMCPSchema.boolean(),
            "sinceMonotonicNanoseconds": TrailMCPSchema.integer(minimum: 0),
        ],
        required: ["client", "active", "sinceMonotonicNanoseconds"]
    )

    private static func getDefinition(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> TrailMCPToolDefinition {
        TrailMCPToolDefinition(
            tool: Tool(
                name: "get_device_control",
                title: "Get device control",
                description: "Reads which agent (CLI or MCP client) currently holds exclusive control of the device, or reports it free. Never opens a Session. To clear an active reservation use release_device_control.",
                inputSchema: TrailMCPSchema.rootObject(
                    properties: TrailMCPToolSupport.inputProperties()
                ),
                annotations: TrailMCPToolSupport.readOnlyAnnotations(title: "Get device control"),
                outputSchema: TrailMCPSchema.rootObject(
                    properties: [
                        "deviceId": TrailMCPSchema.string(),
                        "controller": controllerSchema,
                        "metadata": TrailMCPCommonSchemas.responseMetadata,
                    ],
                    required: ["deviceId", "metadata"]
                )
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
                let state = try await client.deviceControl(deviceID: deviceID)
                let text = if let controller = state.controller {
                    "\(state.deviceID) is controlled by \(label(controller))."
                } else {
                    "\(state.deviceID) is free."
                }
                return try TrailMCPResult.success(text: text, output: state)
            }
        )
    }

    private static func releaseDefinition(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> TrailMCPToolDefinition {
        TrailMCPToolDefinition(
            tool: Tool(
                name: "release_device_control",
                title: "Release device control",
                description: "Clears the active agent's exclusive control reservation on the device immediately without locking it or ending its Session. Needs the user's yes: pass confirm: true only after they agreed.",
                inputSchema: TrailMCPSchema.rootObject(
                    properties: TrailMCPToolSupport.inputProperties()
                ),
                annotations: TrailMCPToolSupport.mutatingAnnotations(
                    title: "Release device control",
                    destructive: true,
                    idempotent: true
                ),
                outputSchema: TrailMCPSchema.rootObject(
                    properties: [
                        "deviceId": TrailMCPSchema.string(),
                        "released": TrailMCPSchema.boolean(),
                        "previousController": controllerSchema,
                        "metadata": TrailMCPCommonSchemas.responseMetadata,
                    ],
                    required: ["deviceId", "released", "metadata"]
                )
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
                let receipt = try await client.releaseDeviceControl(deviceID: deviceID)
                let text = if receipt.released, let previous = receipt.previousController {
                    "Released control of \(receipt.deviceID) from \(label(previous))."
                } else {
                    "\(receipt.deviceID) was already free."
                }
                return try TrailMCPResult.success(text: text, output: receipt)
            }
        )
    }

    private static func label(_ driver: DeviceDriver) -> String {
        driver.client.name ?? "\(driver.client.kind.rawValue) (\(driver.client.instanceID))"
    }
}
