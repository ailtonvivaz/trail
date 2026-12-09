import MCP
import TrailClient

/// Which toolsets the Trail MCP server publishes, the same document as `trail integrations toolsets`
/// and Trail Desktop's Settings › Agents. `list_toolsets` reads; `set_toolsets` changes it. Both live
/// in the `basic` toolset, which cannot be turned off.
enum ToolsetsTool {
    struct SetArguments: Decodable, Sendable {
        let enable: [String]?
        let disable: [String]?
        let only: [String]?
    }

    struct Entry: Codable, Equatable, Sendable {
        let id: String
        let enabled: Bool
        let summary: String
        let tools: Int
    }

    struct ListOutput: Codable, Equatable, Sendable {
        let toolsets: [Entry]
        /// The session's toolsets are fixed by `trail mcp --toolset`.
        let pinned: Bool
        let howToEnable: String
    }

    struct SetOutput: Codable, Equatable, Sendable {
        let enabled: [String]
        let disabled: [String]
        let changed: Bool
        let note: String
    }

    static func definitions(client: any TrailMCPClient) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "list_toolsets",
                    title: "List Toolsets",
                    description:
                        "Lists the Trail toolsets (groups of tools) with whether each is on in this session, what it adds and how many tools it has. Tools of a toolset that is off are not listed; set_toolsets turns one on.",
                    inputSchema: TrailMCPSchema.rootObject(),
                    annotations: TrailMCPToolSupport.readOnlyAnnotations(title: "List Toolsets"),
                    outputSchema: listOutputSchema
                ),
                handler: { arguments in
                    _ = try TrailMCPArgumentDecoder.decode(
                        Arguments.self,
                        from: arguments,
                        allowedKeys: []
                    )
                    let session = try await sessionToolsets(client)
                    let output = listOutput(enabled: session.enabled, pinned: session.pinned)
                    return try TrailMCPResult.success(text: listSummary(session.enabled), output: output)
                }
            ),
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "set_toolsets",
                    title: "Set Toolsets",
                    description:
                        "Turns Trail toolsets on or off for every agent of this installation. Ask the user before changing: pass `enable` and/or `disable` (toolset ids), or `only` for the exact set. `basic` cannot be turned off. \(TrailMCPToolsets.reloadNote)",
                    inputSchema: TrailMCPSchema.rootObject(
                        properties: [
                            "enable": idsSchema("Toolsets to turn on."),
                            "disable": idsSchema("Toolsets to turn off (not basic)."),
                            "only": idsSchema("Exactly these toolsets, plus basic; excludes enable and disable."),
                        ]
                    ),
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Set Toolsets",
                        destructive: false,
                        idempotent: true
                    ),
                    outputSchema: setOutputSchema
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        SetArguments.self,
                        from: arguments,
                        allowedKeys: ["enable", "disable", "only"]
                    )
                    let current = try await client.toolsets()
                    let requested = try requestedToolsets(decoded, current: current.enabled)
                    let saved = try await client.setToolsets(requested)
                    let output = setOutput(
                        saved,
                        changed: saved.enabled != current.enabled,
                        pinned: TrailMCPSessionToolsets.current?.pinned ?? false
                    )
                    return try TrailMCPResult.success(text: setSummary(output), output: output)
                }
            ),
        ]
    }

    // MARK: - Reading and applying

    /// What this session publishes: the server's view inside a session, else the saved setting.
    static func sessionToolsets(_ client: any TrailMCPClient) async throws -> TrailMCPSessionToolsets {
        if let session = TrailMCPSessionToolsets.current { return session }
        return TrailMCPSessionToolsets(enabled: try await client.toolsets().enabled, pinned: false)
    }

    static func listOutput(enabled: Set<TrailToolset>, pinned: Bool) -> ListOutput {
        ListOutput(
            toolsets: TrailToolset.allCases.map { toolset in
                Entry(
                    id: toolset.rawValue,
                    enabled: enabled.contains(toolset),
                    summary: toolset.summary,
                    tools: toolset.toolNames.count
                )
            },
            pinned: pinned,
            howToEnable: pinned ? TrailMCPToolsets.pinnedNote : TrailMCPToolsets.howToEnable
        )
    }

    /// `saved` is the setting the daemon now holds; a pinned session does not follow it.
    static func setOutput(_ saved: TrailToolsetSettings, changed: Bool, pinned: Bool) -> SetOutput {
        SetOutput(
            enabled: TrailToolset.allCases.filter { saved.enabled.contains($0) }.map(\.rawValue),
            disabled: TrailToolset.allCases.filter { !saved.enabled.contains($0) }.map(\.rawValue),
            changed: changed,
            note: pinned ? TrailMCPToolsets.pinnedNote : TrailMCPToolsets.reloadNote
        )
    }

    /// The set the arguments ask for. `only` stands alone; `basic` is never removed.
    static func requestedToolsets(
        _ arguments: SetArguments,
        current: Set<TrailToolset>
    ) throws -> Set<TrailToolset> {
        guard arguments.enable != nil || arguments.disable != nil || arguments.only != nil else {
            throw TrailMCPArgumentError(message: "Pass enable, disable, or only (toolset ids: \(TrailMCPToolsets.ids)).")
        }
        if let only = arguments.only {
            guard arguments.enable == nil, arguments.disable == nil else {
                throw TrailMCPArgumentError(message: "only cannot be combined with enable or disable.")
            }
            return try Set(parse(only)).union([.basic])
        }
        let disable = try parse(arguments.disable ?? [])
        guard !disable.contains(.basic) else {
            throw TrailMCPArgumentError(message: "basic cannot be turned off: it holds the loop and set_toolsets itself.")
        }
        let enable = try parse(arguments.enable ?? [])
        return current.union(enable).subtracting(disable)
    }

    private static func parse(_ ids: [String]) throws -> [TrailToolset] {
        try ids.map { id in
            guard let toolset = TrailToolset(rawValue: id) else {
                throw TrailMCPArgumentError(message: "Unknown toolset '\(id)'. Toolsets: \(TrailMCPToolsets.ids).")
            }
            return toolset
        }
    }

    // MARK: - Text and schemas

    static func listSummary(_ enabled: Set<TrailToolset>) -> String {
        let on = TrailToolset.allCases.filter { enabled.contains($0) }.map(\.rawValue)
        let off = TrailToolset.allCases.filter { !enabled.contains($0) }.map(\.rawValue)
        return "Toolsets on: \(on.joined(separator: ", ")). Off: \(off.isEmpty ? "none" : off.joined(separator: ", "))."
    }

    static func setSummary(_ output: SetOutput) -> String {
        let state = output.changed ? "Toolsets now on" : "Toolsets unchanged, on"
        return "\(state): \(output.enabled.joined(separator: ", "))."
    }

    private struct Arguments: Decodable, Sendable {}

    private static func idsSchema(_ description: String) -> Value {
        TrailMCPSchema.array(
            items: TrailMCPSchema.string(enum: TrailToolset.allCases.map(\.rawValue)),
            maximumItems: TrailToolset.allCases.count,
            description: description
        )
    }

    private static let idArray = TrailMCPSchema.array(
        items: TrailMCPSchema.string(enum: TrailToolset.allCases.map(\.rawValue))
    )

    private static let listOutputSchema = TrailMCPSchema.rootObject(
        properties: [
            "toolsets": TrailMCPSchema.array(
                items: TrailMCPSchema.object(
                    properties: [
                        "id": TrailMCPSchema.string(enum: TrailToolset.allCases.map(\.rawValue)),
                        "enabled": TrailMCPSchema.boolean(),
                        "summary": TrailMCPSchema.string(),
                        "tools": TrailMCPSchema.integer(minimum: 0),
                    ],
                    required: ["id", "enabled", "summary", "tools"]
                )
            ),
            "pinned": TrailMCPSchema.boolean(),
            "howToEnable": TrailMCPSchema.string(),
        ],
        required: ["toolsets", "pinned", "howToEnable"]
    )

    private static let setOutputSchema = TrailMCPSchema.rootObject(
        properties: [
            "enabled": idArray,
            "disabled": idArray,
            "changed": TrailMCPSchema.boolean(),
            "note": TrailMCPSchema.string(),
        ],
        required: ["enabled", "disabled", "changed", "note"]
    )
}
