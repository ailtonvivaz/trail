import MCP
import TrailClient

enum MicrophoneTool {
    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "get_microphone",
                    title: "Read microphone",
                    description: "Reads supported sources and recent activity. When permission is managedBySimulator, injecting means the app has an active input stream. Audio may be silent.",
                    inputSchema: TrailMCPSchema.rootObject(properties: TrailMCPToolSupport.inputProperties()),
                    annotations: TrailMCPToolSupport.readOnlyAnnotations(title: "Read microphone"),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    try TrailMCPArgumentDecoder.rejectUnknownKeys(in: arguments, allowedKeys: ["deviceId"])
                    let deviceID = try selectedDevice(arguments, environmentDeviceID, client)
                    let state = try await client.microphone(deviceID: deviceID)
                    return try result(state)
                }
            ),
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "set_microphone",
                    title: "Set microphone",
                    description: """
                        Check get_microphone for supported sources. Choose host only at the user's request. \
                        On iOS Simulator, host selects the Mac's default input for the entire simulator. \
                        Host requires applicationId for the installed app to observe. Recording may prompt for access in iOS and macOS. \
                        Use off to restore the previous input if unchanged. Retry off if the source is releasing. Off does not mute the microphone.
                        """,
                    inputSchema: TrailMCPSchema.rootObject(properties: selectionProperties, required: ["source"]),
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Set microphone", destructive: false, idempotent: false
                    ),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let deviceID = try selectedDevice(arguments, environmentDeviceID, client)
                    let selection = try TrailMCPArgumentDecoder.decode(
                        MicrophoneSelection.self, from: arguments, allowedKeys: Set(selectionProperties.keys)
                    )
                    let state = try await client.setMicrophone(selection, deviceID: deviceID)
                    return try result(state)
                }
            ),
        ]
    }

    private static func selectedDevice(
        _ arguments: [String: Value], _ environmentDeviceID: String?, _ client: any TrailMCPClient
    ) throws -> String {
        let selector = arguments["deviceId"]
        if let selector, selector.stringValue == nil {
            throw TrailMCPArgumentError(message: "deviceId must be a string.")
        }
        return try TrailMCPToolSupport.selectedDevice(
            explicitDeviceID: selector?.stringValue,
            environmentDeviceID: environmentDeviceID,
            client: client
        )
    }

    private static func result(_ state: MicrophoneState) throws -> CallTool.Result {
        try TrailMCPResult.success(text: "Microphone on \(state.deviceID): \(state.source).", output: state)
    }

    fileprivate static let presetProperties = [
        "source": TrailMCPSchema.string(enum: ["file", "speech"]),
        "applicationId": TrailMCPSchema.string(),
        "path": TrailMCPSchema.string(description: "Absolute path to the audio file on the host."),
        "loop": TrailMCPSchema.boolean(),
        "text": TrailMCPSchema.string(),
        "voice": TrailMCPSchema.string(description: "Name or identifier of an installed voice."),
        "language": TrailMCPSchema.string(description: "Speech language code, such as en-US."),
    ]

    private static let selectionProperties = TrailMCPToolSupport.inputProperties([
        "source": TrailMCPSchema.string(enum: ["host", "off"]),
        "applicationId": TrailMCPSchema.string(),
    ])

    private static let outputSchema = TrailMCPSchema.rootObject(
        properties: [
            "deviceId": TrailMCPSchema.string(),
            "supportedSources": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "unsupportedReason": TrailMCPSchema.string(),
            "source": TrailMCPSchema.string(),
            "applicationId": TrailMCPSchema.string(),
            "injecting": TrailMCPSchema.boolean(),
            "pending": TrailMCPSchema.boolean(),
            "permission": TrailMCPSchema.string(),
            "level": TrailMCPSchema.number(minimum: 0, maximum: 1),
            "history": TrailMCPSchema.array(items: TrailMCPSchema.object(
                properties: [
                    "source": TrailMCPSchema.string(),
                    "kind": TrailMCPSchema.string(),
                    "timestamp": TrailMCPSchema.number(),
                    "duration": TrailMCPSchema.number(),
                    "text": TrailMCPSchema.string(),
                    "fileName": TrailMCPSchema.string(),
                ],
                required: ["source", "kind", "timestamp"]
            )),
        ],
        required: ["deviceId", "supportedSources", "source", "injecting", "pending", "permission", "history"]
    )
}

enum MicrophonePresetTools {
    private struct App: Decodable {
        let applicationId: String
    }

    private struct Save: Decodable {
        let applicationId: String
        let name: String
        let presetId: String?
    }

    private struct Delete: Decodable {
        let applicationId: String
        let presetId: String
    }

    static func definitions(client: any TrailMCPClient) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "list_microphone_presets",
                    title: "List microphone presets",
                    description: "Lists an app's file and speech presets. Check get_microphone for support before using a preset.",
                    inputSchema: TrailMCPSchema.rootObject(
                        properties: ["applicationId": TrailMCPSchema.string()], required: ["applicationId"]
                    ),
                    annotations: TrailMCPToolSupport.readOnlyAnnotations(title: "List microphone presets"),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let app = try TrailMCPArgumentDecoder.decode(App.self, from: arguments, allowedKeys: ["applicationId"])
                    let result = try await client.microphonePresets(applicationID: app.applicationId)
                    return try TrailMCPResult.success(text: "\(result.presets.count) microphone presets.", output: result)
                }
            ),
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "save_microphone_preset",
                    title: "Save microphone preset",
                    description: "Saves a file or speech source for an app without activating it. Pass presetId to update an existing preset.",
                    inputSchema: TrailMCPSchema.rootObject(
                        properties: saveProperties, required: ["applicationId", "name", "source"]
                    ),
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Save microphone preset", destructive: false, idempotent: false
                    ),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let fields = try TrailMCPArgumentDecoder.decode(
                        Save.self, from: arguments, allowedKeys: Set(saveProperties.keys)
                    )
                    let selection = try TrailMCPArgumentDecoder.decode(
                        MicrophoneSelection.self, from: arguments, allowedKeys: Set(saveProperties.keys)
                    )
                    let preset = MicrophonePreset(id: fields.presetId ?? "", name: fields.name, selection: selection)
                    let result = try await client.saveMicrophonePreset(preset)
                    return try TrailMCPResult.success(text: "Saved microphone preset for \(fields.applicationId).", output: result)
                }
            ),
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "delete_microphone_preset",
                    title: "Delete microphone preset",
                    description: "Deletes an app's saved microphone preset. Find its ID with list_microphone_presets.",
                    inputSchema: TrailMCPSchema.rootObject(
                        properties: ["applicationId": TrailMCPSchema.string(), "presetId": TrailMCPSchema.string()],
                        required: ["applicationId", "presetId"]
                    ),
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Delete microphone preset", destructive: true, idempotent: true
                    ),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let request = try TrailMCPArgumentDecoder.decode(
                        Delete.self, from: arguments, allowedKeys: ["applicationId", "presetId"]
                    )
                    let result = try await client.deleteMicrophonePreset(
                        id: request.presetId, applicationID: request.applicationId
                    )
                    return try TrailMCPResult.success(text: "Deleted microphone preset \(request.presetId).", output: result)
                }
            ),
        ]
    }

    private static let saveProperties = MicrophoneTool.presetProperties.merging([
        "name": TrailMCPSchema.string(),
        "presetId": TrailMCPSchema.string(),
    ]) { _, replacement in replacement }

    private static let outputSchema = TrailMCPSchema.rootObject(
        properties: [
            "applicationId": TrailMCPSchema.string(),
            "presets": TrailMCPSchema.array(items: TrailMCPSchema.object(
                properties: [
                    "id": TrailMCPSchema.string(),
                    "name": TrailMCPSchema.string(),
                    "selection": TrailMCPSchema.object(
                        properties: MicrophoneTool.presetProperties, required: ["source", "applicationId"]
                    ),
                ],
                required: ["id", "name", "selection"]
            )),
        ],
        required: ["applicationId", "presets"]
    )
}
