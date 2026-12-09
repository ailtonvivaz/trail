import MCP
import TrailClient

/// What quitting Trail does, the same document as `trail quit-settings` and Trail Desktop's
/// Settings › General. `get_quit_settings` reads; `set_quit_settings` changes one or both.
enum QuitSettingsTool {
    private struct Arguments: Decodable, Sendable {
        let keepInMenuBar: Bool?
        let devicesOnQuit: TrailQuitDevicesPolicy?
    }

    static func definitions(client: any TrailMCPClient) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "get_quit_settings",
                    title: "Get Quit Settings",
                    description:
                        "Reads what quitting Trail does, same as `trail quit-settings`: `keepInMenuBar` (true: Quit in Trail Desktop, ⌘Q, closes only the Desktop and Trail stays in the menu bar; false: it quits Trail completely) and `devicesOnQuit` (what happens to the devices Trail started when it quits completely: `ask`, `shutDown`, `keepRunning`).",
                    inputSchema: TrailMCPSchema.rootObject(),
                    annotations: TrailMCPToolSupport.readOnlyAnnotations(title: "Get Quit Settings"),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    _ = try TrailMCPArgumentDecoder.decode(
                        Arguments.self,
                        from: arguments,
                        allowedKeys: []
                    )
                    let settings = try await client.quitSettings()
                    return try TrailMCPResult.success(text: summary(settings), output: settings)
                }
            ),
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "set_quit_settings",
                    title: "Set Quit Settings",
                    description:
                        "Changes what quitting Trail does, same as `trail quit-settings`. Pass `keepInMenuBar` and/or `devicesOnQuit` (`ask`: Trail Desktop asks; `shutDown`; `keepRunning`). Only change these when the person asks. Returns the settings after the change.",
                    inputSchema: TrailMCPSchema.rootObject(
                        properties: [
                            "keepInMenuBar": TrailMCPSchema.boolean(
                                description: "True: ⌘Q closes only Trail Desktop. False: ⌘Q quits Trail completely."
                            ),
                            "devicesOnQuit": TrailMCPSchema.string(
                                description: "The devices Trail started, when Trail quits completely.",
                                enum: TrailQuitDevicesPolicy.allCases.map(\.rawValue)
                            ),
                        ]
                    ),
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Set Quit Settings",
                        destructive: false,
                        idempotent: true
                    ),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        Arguments.self,
                        from: arguments,
                        allowedKeys: ["keepInMenuBar", "devicesOnQuit"]
                    )
                    guard decoded.keepInMenuBar != nil || decoded.devicesOnQuit != nil else {
                        throw TrailMCPArgumentError(
                            message: "Pass keepInMenuBar, devicesOnQuit, or both."
                        )
                    }
                    let settings = try await client.changeQuitSettings(
                        keepInMenuBar: decoded.keepInMenuBar,
                        devicesOnQuit: decoded.devicesOnQuit
                    )
                    return try TrailMCPResult.success(text: summary(settings), output: settings)
                }
            ),
        ]
    }

    static func summary(_ settings: TrailQuitSettings) -> String {
        let quit = settings.keepInMenuBar
            ? "⌘Q closes only Trail Desktop; Trail stays in the menu bar"
            : "⌘Q quits Trail completely"
        return "\(quit); devices on quit: \(settings.devicesOnQuit.rawValue)."
    }

    private static let outputSchema = TrailMCPSchema.rootObject(
        properties: [
            "keepInMenuBar": TrailMCPSchema.boolean(),
            "devicesOnQuit": TrailMCPSchema.string(enum: TrailQuitDevicesPolicy.allCases.map(\.rawValue)),
        ],
        required: ["keepInMenuBar", "devicesOnQuit"]
    )
}
