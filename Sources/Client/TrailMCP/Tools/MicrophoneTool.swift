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
                    description: """
                        Lists the sources (file, speech, silence, and host for a real input), the inputs host can play and \
                        recent recordings. Only iOS Simulator needs Trail Microphone. If unsupportedReason is \
                        driverRequired, ask the user to run trail microphone driver install. For restartRequired, restore \
                        sound with stop_device (operation restart) after the user agrees.
                        """,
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
                        Chooses what the microphone of the entire simulator or emulator hears: a file, speech, silence, or \
                        host, a real input (input, an id from get_microphone; the default one without it). host carries \
                        the sound around the person and needs their yes: pass confirm: true only after they agreed. Each \
                        recording starts playback from the beginning. applicationId names the app under test. It still \
                        needs microphone permission. Use off to restore the previous input. Retry off if the source is \
                        releasing.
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
                    guard sources.contains(selection.source) else {
                        throw TrailMCPArgumentError(message: "source must be one of \(sources.joined(separator: ", ")).")
                    }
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

    private static let sources = ["file", "speech", "silence", "host", "off"]

    /// The state, with the input the host source plays in place of the whole selection.
    private struct Output: Codable {
        let deviceId: String
        let supportedSources: [String]
        let unsupportedReason: String?
        let source: String
        let applicationId: String?
        let injecting: Bool
        let pending: Bool
        let permission: String
        let history: [MicrophoneEvent]
        let level: Double?
        let audioDuration: Double?
        let input: String?
        let inputs: [Input]
        let defaultInput: String?

        struct Input: Codable {
            let id: String
            let name: String
        }
    }

    private static func result(_ state: MicrophoneState) throws -> CallTool.Result {
        let output = Output(
            deviceId: state.deviceID,
            supportedSources: state.supportedSources,
            unsupportedReason: state.unsupportedReason,
            source: state.source,
            applicationId: state.applicationID,
            injecting: state.injecting,
            pending: state.pending,
            permission: state.permission,
            history: state.history,
            level: state.level,
            audioDuration: state.audioDuration,
            input: state.selection?.input,
            inputs: state.inputs.map { .init(id: $0.id, name: $0.name) },
            defaultInput: state.defaultInput
        )
        return try TrailMCPResult.success(text: "Microphone on \(state.deviceID): \(state.source).", output: output)
    }

    fileprivate static let presetProperties = [
        "source": TrailMCPSchema.string(enum: ["file", "speech"]),
        "applicationId": TrailMCPSchema.string(),
        "path": TrailMCPSchema.string(description: "Absolute path to the audio file on the host."),
        "loop": TrailMCPSchema.boolean(),
        "text": TrailMCPSchema.string(description: "Up to 256 characters."),
        "voice": TrailMCPSchema.string(description: "Name or identifier of an installed voice."),
        "language": TrailMCPSchema.string(description: "Speech language code, such as en-US."),
    ]

    private static let selectionProperties = TrailMCPToolSupport.inputProperties(
        presetProperties.merging([
            "source": TrailMCPSchema.string(enum: sources),
            "input": TrailMCPSchema.string(description: "For host, the id of the input to play."),
        ]) { _, new in new }
    )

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
            "audioDuration": TrailMCPSchema.number(),
            "input": TrailMCPSchema.string(),
            "inputs": TrailMCPSchema.array(items: TrailMCPSchema.object(
                properties: ["id": TrailMCPSchema.string(), "name": TrailMCPSchema.string()],
                required: ["id", "name"]
            )),
            "defaultInput": TrailMCPSchema.string(),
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
        required: ["deviceId", "supportedSources", "source", "injecting", "pending", "permission", "history", "inputs"]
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
        let pinned: Bool?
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
                    description: "Lists an app's file and speech presets: pinned ones and the five it heard most recently (pinned false). Check get_microphone for support before using a preset.",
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
                    description: "Saves a file or speech source for an app without activating it, pinned unless pinned is false. Pass presetId to rename, change or pin an existing one.",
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
                    let preset = MicrophonePreset(
                        id: fields.presetId ?? "", name: fields.name, selection: selection, pinned: fields.pinned ?? true
                    )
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
        "pinned": TrailMCPSchema.boolean(),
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
                    "pinned": TrailMCPSchema.boolean(),
                    "usedAt": TrailMCPSchema.number(),
                ],
                required: ["id", "name", "selection", "pinned"]
            )),
        ],
        required: ["applicationId", "presets"]
    )
}
