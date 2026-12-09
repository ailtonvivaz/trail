import MCP
import TrailClient

/// The daemon-wide settings of physical devices: `get_device_preferences` reads them and
/// `set_device_preferences` changes them (`trail devices wifi-on-plug [on|off]`, which the Desktop
/// shows in its Devices settings). Two tools so each one's annotations are true for everything it does.
enum DevicePreferencesTool {
    static let infoName = "get_device_preferences"
    static let name = "set_device_preferences"

    private static let outputSchema = TrailMCPSchema.rootObject(
        properties: [
            "turnOnWirelessWhenPlugged": TrailMCPSchema.boolean(
                description: "Trail turns on a device's Wi-Fi debugging as soon as it is plugged in."
            )
        ],
        required: ["turnOnWirelessWhenPlugged"]
    )

    private struct EmptyArguments: Decodable, Sendable {}

    private struct SetArguments: Decodable, Sendable {
        let turnOnWirelessWhenPlugged: Bool
    }

    static func definitions(client: any TrailMCPClient) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: infoName,
                    title: "Read physical device settings",
                    description: "Reads Trail's settings for physical devices: turnOnWirelessWhenPlugged (off by default). Change it with set_device_preferences.",
                    inputSchema: TrailMCPSchema.rootObject(),
                    annotations: TrailMCPToolSupport.readOnlyAnnotations(title: "Read physical device settings"),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    _ = try TrailMCPArgumentDecoder.decode(
                        EmptyArguments.self,
                        from: arguments,
                        allowedKeys: []
                    )
                    let preferences = try await client.physicalDevicePreferences()
                    return try TrailMCPResult.success(
                        text: "wifi-on-plug: \(preferences.turnOnWirelessWhenPlugged ? "on" : "off")",
                        output: preferences
                    )
                }
            ),
            TrailMCPToolDefinition(
                tool: Tool(
                    name: name,
                    title: "Change physical device settings",
                    description: "Sets turnOnWirelessWhenPlugged, the same as `trail devices wifi-on-plug on|off`. true makes Trail turn on Wi-Fi debugging, through the cable, on every physical device plugged in, now and later: it changes a setting on the device. false stops doing it and leaves each device's own Wi-Fi setting as it is. Returns the settings as they are now.",
                    inputSchema: TrailMCPSchema.rootObject(
                        properties: [
                            "turnOnWirelessWhenPlugged": TrailMCPSchema.boolean(
                                description: "true to turn Wi-Fi debugging on for plugged-in devices, false to stop."
                            )
                        ],
                        required: ["turnOnWirelessWhenPlugged"]
                    ),
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Change physical device settings",
                        destructive: false,
                        idempotent: true
                    ),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        SetArguments.self,
                        from: arguments,
                        allowedKeys: ["turnOnWirelessWhenPlugged"]
                    )
                    let preferences = try await client.setPhysicalDevicePreferences(
                        PhysicalDevicePreferences(turnOnWirelessWhenPlugged: decoded.turnOnWirelessWhenPlugged)
                    )
                    return try TrailMCPResult.success(
                        text: "wifi-on-plug: \(preferences.turnOnWirelessWhenPlugged ? "on" : "off")",
                        output: preferences
                    )
                }
            ),
        ]
    }
}
