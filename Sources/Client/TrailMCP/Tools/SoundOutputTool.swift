import MCP
import TrailClient

enum SoundOutputTool {
    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "get_sound_output",
                    title: "Read sound output",
                    description: """
                        Reads whether the person hears this simulator or emulator on the Mac. A device you use is silent \
                        there by default; videos still record its sound. played says it made a sound since you started \
                        using it.
                        """,
                    inputSchema: TrailMCPSchema.rootObject(properties: TrailMCPToolSupport.inputProperties()),
                    annotations: TrailMCPToolSupport.readOnlyAnnotations(title: "Read sound output"),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let request = try TrailMCPArgumentDecoder.decode(Read.self, from: arguments, allowedKeys: ["deviceId"])
                    let deviceID = try selectedDevice(request.deviceId, environmentDeviceID, client)
                    return try result(try await client.soundOutput(deviceID: deviceID))
                }
            ),
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "set_sound_output",
                    title: "Set sound output",
                    description: """
                        Lets the person hear this device on the Mac (muted false) or silences it again, until you finish \
                        using it. Turn it on only when they ask. It never changes what the person chose: that fails with \
                        forbidden.
                        """,
                    inputSchema: TrailMCPSchema.rootObject(
                        properties: TrailMCPToolSupport.inputProperties(["muted": TrailMCPSchema.boolean()]),
                        required: ["muted"]
                    ),
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Set sound output", destructive: false, idempotent: true
                    ),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let request = try TrailMCPArgumentDecoder.decode(
                        Change.self, from: arguments, allowedKeys: ["deviceId", "muted"]
                    )
                    let deviceID = try selectedDevice(request.deviceId, environmentDeviceID, client)
                    return try result(try await client.changeSoundOutput(.muted(request.muted), deviceID: deviceID))
                }
            ),
        ]
    }

    private struct Read: Decodable {
        let deviceId: String?
    }

    private struct Change: Decodable {
        let deviceId: String?
        let muted: Bool
    }

    /// What an agent can act on: the Mac's outputs are the person's to choose.
    private struct Output: Codable {
        let deviceId: String
        let heard: Bool
        let silence: String?
        let played: Bool
        let needsDriver: Bool
        let unsupportedReason: String?
    }

    private static func selectedDevice(
        _ explicit: String?, _ environmentDeviceID: String?, _ client: any TrailMCPClient
    ) throws -> String {
        try TrailMCPToolSupport.selectedDevice(
            explicitDeviceID: explicit, environmentDeviceID: environmentDeviceID, client: client
        )
    }

    private static func result(_ state: SoundOutputState) throws -> CallTool.Result {
        let output = Output(
            deviceId: state.deviceID, heard: state.silence == nil, silence: state.silence, played: state.played,
            needsDriver: state.needsDriver, unsupportedReason: state.unsupportedReason
        )
        return try TrailMCPResult.success(text: soundOutputLine(state), output: output)
    }

    private static func soundOutputLine(_ state: SoundOutputState) -> String {
        switch state.silence {
        case "person": "The person turned this device's sound off."
        case "agent": "Silent on the Mac while an agent uses the device."
        case "outputMissing": "Silent: the output the person chose is not connected."
        default: "The person hears this device on the Mac."
        }
    }

    private static let outputSchema = TrailMCPSchema.rootObject(
        properties: [
            "deviceId": TrailMCPSchema.string(),
            "heard": TrailMCPSchema.boolean(),
            "silence": TrailMCPSchema.string(enum: ["person", "agent", "outputMissing"]),
            "played": TrailMCPSchema.boolean(),
            "needsDriver": TrailMCPSchema.boolean(),
            "unsupportedReason": TrailMCPSchema.string(),
        ],
        required: ["deviceId", "heard", "played", "needsDriver"]
    )
}
