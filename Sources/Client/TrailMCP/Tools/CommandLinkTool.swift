import Foundation
import MCP
import TrailInstallation

/// The terminal `trail` command link (`~/.local/bin/trail`): the same operations as `trail cli`
/// and the Desktop's Settings. Reading is local like the CLI's `trail cli status`; the change
/// asks the user first (`confirm`, see `TrailMCPHumanInput`), because it decides which Trail a
/// terminal runs. Watching it change is `wait_for_state_change` topic `commandLink`.
enum CommandLinkTool {
    private struct EmptyArguments: Decodable, Sendable {}

    private struct ChangeArguments: Decodable, Sendable {
        let operation: String
    }

    static func definitions(client: any TrailMCPClient) -> [TrailMCPToolDefinition] {
        [info(client: client), change(client: client)]
    }

    private static func info(client: any TrailMCPClient) -> TrailMCPToolDefinition {
        TrailMCPToolDefinition(
            tool: Tool(
                name: "get_command_link",
                title: "Get command link",
                description: "Where the terminal `trail` command link points (state absent, points_here, points_to_another_trail or not_trails; target, version, channel) and whether this process's PATH finds it, as trail cli status reports it. Change it with set_command_link; follow it with wait_for_state_change topic commandLink.",
                inputSchema: TrailMCPSchema.rootObject(),
                annotations: TrailMCPToolSupport.readOnlyAnnotations(title: "Get command link"),
                outputSchema: outputSchema
            ),
            handler: { arguments in
                _ = try TrailMCPArgumentDecoder.decode(EmptyArguments.self, from: arguments, allowedKeys: [])
                let report = try client.commandLinkReport()
                return try TrailMCPResult.success(text: text(for: report), output: report)
            }
        )
    }

    private static func change(client: any TrailMCPClient) -> TrailMCPToolDefinition {
        TrailMCPToolDefinition(
            tool: Tool(
                name: "set_command_link",
                title: "Set command link",
                description: "Links this Trail as the terminal `trail` command (install; refuses a live link to another Trail), points it here over another Trail (replace) or removes the link when it points here or is broken (remove). Decides which Trail a terminal runs, so the user confirms first. Never edits shell profiles; a Homebrew install is refused. Read it with get_command_link.",
                inputSchema: TrailMCPSchema.rootObject(
                    properties: [
                        "operation": TrailMCPSchema.string(
                            description: "install, replace or remove.",
                            enum: TrailCommandLinkAction.allCases.map(\.rawValue)
                        ),
                    ],
                    required: ["operation"]
                ),
                annotations: TrailMCPToolSupport.mutatingAnnotations(
                    title: "Set command link",
                    destructive: false,
                    idempotent: true
                ),
                outputSchema: outputSchema
            ),
            handler: { arguments in
                let decoded = try TrailMCPArgumentDecoder.decode(
                    ChangeArguments.self,
                    from: arguments,
                    allowedKeys: ["operation"]
                )
                guard let action = TrailCommandLinkAction(rawValue: decoded.operation) else {
                    throw TrailMCPArgumentError(message: "operation must be install, replace or remove.")
                }
                let report = try client.changeCommandLink(action)
                return try TrailMCPResult.success(text: text(for: report), output: report)
            }
        )
    }

    private static func text(for report: TrailCommandLinkReport) -> String {
        let target = report.target.map { " -> \($0)" } ?? ""
        return "Command link \(report.state.rawValue)\(target)."
    }

    private static let outputSchema = TrailMCPSchema.rootObject(
        properties: [
            "location": TrailMCPSchema.string(),
            "state": TrailMCPSchema.string(enum: TrailCommandLinkStatus.State.allCases.map(\.rawValue)),
            "target": TrailMCPSchema.string(),
            "targetExists": TrailMCPSchema.boolean(),
            "targetVersion": TrailMCPSchema.string(),
            "directoryOnPath": TrailMCPSchema.boolean(),
            "pathHint": TrailMCPSchema.string(),
            "firstOnPath": TrailMCPSchema.string(),
            "channel": TrailMCPSchema.string(enum: TrailInstallationChannel.allCases.map(\.rawValue)),
            "message": TrailMCPSchema.string(),
        ],
        required: ["state", "directoryOnPath", "channel"]
    )
}
