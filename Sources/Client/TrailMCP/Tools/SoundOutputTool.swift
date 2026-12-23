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
                        Reads whether this simulator or emulator is heard on the Mac, where it plays (output) and the \
                        Mac's outputs. A device you use is silent there by default (muteForAgents); videos still record \
                        its sound. played says it made a sound since you started using it.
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
                        Changes one thing. muted false makes this device heard on the Mac and true silences it. Act on the \
                        device first: then it ends when you finish. Before your first action it stays with the device, and a \
                        device that agents mute goes silent again as you start. output stays with the device: system (the Mac's current output), none (no sound) or an id \
                        from get_sound_output. muteForAgents false lets it be heard whenever an agent uses it.
                        """,
                    inputSchema: TrailMCPSchema.rootObject(properties: changeProperties),
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Set sound output", destructive: false, idempotent: true
                    ),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let request = try TrailMCPArgumentDecoder.decode(
                        Change.self, from: arguments, allowedKeys: Set(changeProperties.keys)
                    )
                    let deviceID = try selectedDevice(request.deviceId, environmentDeviceID, client)
                    return try result(try await client.changeSoundOutput(try request.change(), deviceID: deviceID))
                }
            ),
        ]
    }

    private struct Read: Decodable {
        let deviceId: String?
    }

    private struct Change: Decodable {
        let deviceId: String?
        let muted: Bool?
        let output: String?
        let muteForAgents: Bool?

        func change() throws -> SoundOutputChange {
            switch (muted, output, muteForAgents) {
            case let (muted?, nil, nil): .muted(muted)
            case let (nil, output?, nil): .output(output)
            case let (nil, nil, mute?): .muteForAgents(mute)
            default:
                throw TrailMCPArgumentError(message: "Give exactly one of muted, output and muteForAgents.")
            }
        }
    }

    /// The state without what only a screen shows.
    private struct Output: Codable {
        let deviceId: String
        let heard: Bool
        let silence: String?
        let played: Bool
        let needsDriver: Bool
        let output: String
        let outputAvailable: Bool
        let muteForAgents: Bool
        let outputs: [SoundOutputState.Output]
        let defaultOutput: String?
        let unsupportedReason: String?
    }

    private static let changeProperties = TrailMCPToolSupport.inputProperties([
        "muted": TrailMCPSchema.boolean(),
        "output": TrailMCPSchema.string(),
        "muteForAgents": TrailMCPSchema.boolean(),
    ])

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
            needsDriver: state.needsDriver, output: state.output, outputAvailable: state.outputAvailable,
            muteForAgents: state.muteForAgents, outputs: state.outputs, defaultOutput: state.defaultOutput,
            unsupportedReason: state.unsupportedReason
        )
        return try TrailMCPResult.success(text: soundOutputLine(state), output: output)
    }

    private static func soundOutputLine(_ state: SoundOutputState) -> String {
        switch state.silence {
        case "person": "This device's sound is turned off."
        case "agent": "Silent on the Mac while an agent uses the device."
        default: "This device is heard on the Mac."
        }
    }

    private static let outputSchema = TrailMCPSchema.rootObject(
        properties: [
            "deviceId": TrailMCPSchema.string(),
            "heard": TrailMCPSchema.boolean(),
            "silence": TrailMCPSchema.string(enum: ["person", "agent"]),
            "played": TrailMCPSchema.boolean(),
            "needsDriver": TrailMCPSchema.boolean(),
            "output": TrailMCPSchema.string(),
            "outputAvailable": TrailMCPSchema.boolean(),
            "muteForAgents": TrailMCPSchema.boolean(),
            "outputs": TrailMCPSchema.array(items: TrailMCPSchema.object(
                properties: ["id": TrailMCPSchema.string(), "name": TrailMCPSchema.string()],
                required: ["id", "name"]
            )),
            "defaultOutput": TrailMCPSchema.string(),
            "unsupportedReason": TrailMCPSchema.string(),
        ],
        required: ["deviceId", "heard", "played", "needsDriver", "output", "outputAvailable", "muteForAgents", "outputs"]
    )
}
