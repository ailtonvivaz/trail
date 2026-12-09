import MCP
import TrailClient

/// `restart_adb_server`: restarts the adb server the Android devices connect through
/// (`trail doctor --fix adb-server`). It disturbs every program that shares that server for about a
/// second, so the person decides: the tool is one of `TrailMCPHumanInput.confirmedTools`. The
/// server asks through elicitation when the client can, and otherwise answers
/// `confirmation_required` until the call carries `confirm: true`; the handler runs only after
/// that, and never sees `confirm`.
enum ADBServerRestartTool {
    static let name = "restart_adb_server"

    static func definitions(client: any TrailMCPClient) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: name,
                    title: "Restart the adb server",
                    description: "Restarts the adb server physical Android devices connect through (adb kill-server, then adb start-server), the same as `trail doctor --fix adb-server --confirm`. Use it when run_doctor reports an adb server Trail did not start (for example other_program) and the device's Wi-Fi route does not come back. \(ADBServerRestartNotice.warning) Needs the user's yes: pass confirm: true only after they agreed. Fails capability_unavailable without an Android SDK and host_transport_unavailable (retryable) when the server did not come back.",
                    inputSchema: TrailMCPSchema.rootObject(),
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Restart the adb server",
                        // Every call kills the server shared with other programs.
                        destructive: true,
                        idempotent: false
                    ),
                    outputSchema: TrailMCPSchema.rootObject(
                        properties: ["restarted": TrailMCPSchema.boolean()],
                        required: ["restarted"]
                    )
                ),
                handler: { arguments in
                    _ = try TrailMCPArgumentDecoder.decode(
                        EmptyArguments.self,
                        from: arguments,
                        allowedKeys: []
                    )
                    try await client.restartADBServer()
                    return try TrailMCPResult.success(
                        text: "The adb server was restarted and is running.",
                        output: Output(restarted: true)
                    )
                }
            )
        ]
    }

    private struct EmptyArguments: Decodable, Sendable {}

    private struct Output: Codable, Sendable {
        let restarted: Bool
    }
}
