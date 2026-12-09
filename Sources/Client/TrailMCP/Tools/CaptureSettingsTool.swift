import MCP
import TrailClient

/// What Captures do, the same document as `trail capture settings` and Trail Desktop's Settings.
/// `get_capture_settings` reads; `set_capture_settings` changes one or both fields.
enum CaptureSettingsTool {
    private struct Arguments: Decodable, Sendable {
        let deviceSound: Bool?
        let soundReminderSuppressed: Bool?
    }

    static func definitions(client: any TrailMCPClient) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "get_capture_settings",
                    title: "Get Capture Settings",
                    description:
                        "Reads what Captures do, same as `trail capture settings`: `deviceSound` (a screen video records the device's sound), `soundReminderSuppressed` and `systemAudioPermission` (macOS System Audio Recording: `granted`, `denied`, `notDetermined`).",
                    inputSchema: TrailMCPSchema.rootObject(),
                    annotations: TrailMCPToolSupport.readOnlyAnnotations(title: "Get Capture Settings"),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    _ = try TrailMCPArgumentDecoder.decode(
                        Arguments.self,
                        from: arguments,
                        allowedKeys: []
                    )
                    let settings = try await client.captureSettings()
                    return try TrailMCPResult.success(text: summary(settings), output: output(settings))
                }
            ),
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "set_capture_settings",
                    title: "Set Capture Settings",
                    description:
                        "Changes what Captures do, same as `trail capture settings`. Pass `deviceSound` (true: videos record the device's sound on the iOS Simulator, the Android Emulator, Android \(TrailDeviceSoundRequirement.minimumAndroidMajorVersion)+ and iPhone/iPad on iOS \(TrailDeviceSoundRequirement.minimumIOSMajorVersion)+; turning it on asks macOS for System Audio Recording) and/or `soundReminderSuppressed`. Only change these when the person asks. For one video use capture_screen `deviceSound`. Returns the settings after the change.",
                    inputSchema: TrailMCPSchema.rootObject(
                        properties: [
                            "deviceSound": TrailMCPSchema.boolean(
                                description: "True: a screen video records the device's sound. False: no sound."
                            ),
                            "soundReminderSuppressed": TrailMCPSchema.boolean(
                                description: "True: Trail Desktop stops reminding that a video has no sound."
                            ),
                        ]
                    ),
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Set Capture Settings",
                        destructive: false,
                        idempotent: true
                    ),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        Arguments.self,
                        from: arguments,
                        allowedKeys: ["deviceSound", "soundReminderSuppressed"]
                    )
                    guard decoded.deviceSound != nil || decoded.soundReminderSuppressed != nil else {
                        throw TrailMCPArgumentError(
                            message: "Pass deviceSound, soundReminderSuppressed, or both."
                        )
                    }
                    let settings = try await client.changeCaptureSettings(
                        recordsDeviceSound: decoded.deviceSound,
                        soundReminderSuppressed: decoded.soundReminderSuppressed
                    )
                    return try TrailMCPResult.success(text: summary(settings), output: output(settings))
                }
            ),
        ]
    }

    /// The brief response: the three fields a client can act on, named as the tool's parameters.
    struct Brief: Codable, Equatable, Sendable {
        let deviceSound: Bool
        let soundReminderSuppressed: Bool
        let systemAudioPermission: TrailSystemAudioPermission
    }

    static func output(_ settings: TrailCaptureSettings) -> Brief {
        Brief(
            deviceSound: settings.recordsDeviceSound,
            soundReminderSuppressed: settings.soundReminderSuppressed,
            systemAudioPermission: settings.systemAudioPermission
        )
    }

    static func summary(_ settings: TrailCaptureSettings) -> String {
        let sound = settings.recordsDeviceSound ? "videos record the device's sound" : "videos record no sound"
        return "\(sound); System Audio Recording: \(settings.systemAudioPermission.rawValue)."
    }

    private static let outputSchema = TrailMCPSchema.rootObject(
        properties: [
            "deviceSound": TrailMCPSchema.boolean(),
            "soundReminderSuppressed": TrailMCPSchema.boolean(),
            "systemAudioPermission": TrailMCPSchema.string(enum: TrailSystemAudioPermission.allCases.map(\.rawValue)),
        ],
        required: ["deviceSound", "soundReminderSuppressed", "systemAudioPermission"]
    )
}
