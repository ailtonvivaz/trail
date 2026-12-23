import MCP
import TrailClient
import TrailLogging

/// Which toolsets the Trail MCP server publishes. A session starts with the saved setting, the same
/// document as `trail integrations toolsets` and Trail Desktop's Settings › Agents. `list_toolsets`
/// reads both; `set_toolsets` changes the session and, with `save`, the setting too. Both live in the
/// `basic` toolset, which cannot be turned off.
enum ToolsetsTool {
    private static let logger = TrailLogger(.mcp, "toolsets")

    struct SetArguments: Decodable, Sendable {
        let enable: [String]?
        let disable: [String]?
        let only: [String]?
        let save: Bool?
    }

    struct Entry: Codable, Equatable, Sendable {
        let id: String
        /// On in this session.
        let enabled: Bool
        /// On in the setting sessions start with; absent when the daemon cannot say.
        let saved: Bool?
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
        /// This session's toolsets after the call.
        let enabled: [String]
        let disabled: [String]
        /// The setting sessions start with, after a call that saved it.
        let saved: [String]?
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
                        "Lists the Trail toolsets (groups of tools) with whether each is on in this session (enabled) and in the setting sessions start with (saved), what it adds and how many tools it has. Tools of a toolset that is off are not listed; set_toolsets turns one on.",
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
                    let output = listOutput(session, saved: await savedToolsets(client))
                    return try TrailMCPResult.success(text: listSummary(session.enabled), output: output)
                }
            ),
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "set_toolsets",
                    title: "Set Toolsets",
                    description:
                        "Turns Trail toolsets on or off in this session. Turn on what the task needs, without asking. Pass `enable` and/or `disable` (toolset ids), or `only` for the exact set. `basic` cannot be turned off. `save: true` also changes what every agent of this installation starts with: only when the user asks for it. \(TrailMCPToolsets.reloadNote)",
                    inputSchema: TrailMCPSchema.rootObject(
                        properties: [
                            "enable": idsSchema("Toolsets to turn on."),
                            "disable": idsSchema("Toolsets to turn off (not basic)."),
                            "only": idsSchema("Exactly these toolsets, plus basic; excludes enable and disable."),
                            "save": TrailMCPSchema.boolean(
                                description: "Also change the setting every session starts with; without it only this session changes."
                            ),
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
                        allowedKeys: ["enable", "disable", "only", "save"]
                    )
                    let output = try await apply(decoded, client: client)
                    return try TrailMCPResult.success(text: setSummary(output), output: output)
                }
            ),
        ]
    }

    // MARK: - Reading and applying

    /// What this session publishes: the server's view inside a session, else the saved setting.
    static func sessionToolsets(_ client: any TrailMCPClient) async throws -> TrailMCPSessionToolsets {
        if let session = await TrailMCPToolPublication.current?.session { return session }
        return TrailMCPSessionToolsets(enabled: try await client.toolsets().enabled, pinned: false)
    }

    /// The setting sessions start with; nil when the daemon cannot say, which hides nothing of the session.
    private static func savedToolsets(_ client: any TrailMCPClient) async -> Set<TrailToolset>? {
        do {
            return try await client.toolsets().enabled
        } catch {
            logger.debug("list_toolsets could not read the saved toolsets", ["error": .error(error)])
            return nil
        }
    }

    private static func listOutput(_ session: TrailMCPSessionToolsets, saved: Set<TrailToolset>?) -> ListOutput {
        ListOutput(
            toolsets: TrailToolset.allCases.map { toolset in
                Entry(
                    id: toolset.rawValue,
                    enabled: session.enabled.contains(toolset),
                    saved: saved?.contains(toolset),
                    summary: toolset.summary,
                    tools: toolset.toolNames.count
                )
            },
            pinned: session.pinned,
            howToEnable: TrailMCPToolsets.guidance(pinned: session.pinned)
        )
    }

    /// Applies the change to this session and, with `save`, to the setting sessions start with. Only that
    /// setting can change when the session is pinned, or when there is none (outside a server).
    private static func apply(_ arguments: SetArguments, client: any TrailMCPClient) async throws -> SetOutput {
        let publication = TrailMCPToolPublication.current
        let pinned = await publication?.session.pinned ?? true
        guard !pinned || arguments.save == true else {
            throw TrailMCPArgumentError(message: TrailMCPToolsets.pinnedNote)
        }
        var changed = false
        var saved: TrailToolsetSettings?
        // The daemon's part comes first: when it fails, nothing has changed yet.
        if arguments.save == true {
            let before = try await client.toolsets()
            let after = try await client.setToolsets(requestedToolsets(arguments, current: before.enabled))
            changed = after != before
            saved = after
        }
        if let publication, !pinned {
            // Known here, the setting does not come back a moment later, through the topic, over what the
            // session asks for next.
            if let saved { await publication.follow(saved) }
            let sessionChanged = try await publication.apply { try requestedToolsets(arguments, current: $0) }
            changed = changed || sessionChanged
        }
        let enabled = try await sessionToolsets(client).enabled
        return SetOutput(
            enabled: ids { enabled.contains($0) },
            disabled: ids { !enabled.contains($0) },
            saved: saved.map { saved in ids { saved.enabled.contains($0) } },
            changed: changed,
            note: pinned ? TrailMCPToolsets.pinnedNote : TrailMCPToolsets.reloadNote
        )
    }

    /// In the order the toolsets are listed.
    private static func ids(where isIncluded: (TrailToolset) -> Bool) -> [String] {
        TrailToolset.allCases.filter(isIncluded).map(\.rawValue)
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

    private static func listSummary(_ enabled: Set<TrailToolset>) -> String {
        let on = ids { enabled.contains($0) }
        let off = ids { !enabled.contains($0) }
        return "Toolsets on: \(on.joined(separator: ", ")). Off: \(off.isEmpty ? "none" : off.joined(separator: ", "))."
    }

    private static func setSummary(_ output: SetOutput) -> String {
        var text = "Toolsets on in this session: \(output.enabled.joined(separator: ", "))."
        if let saved = output.saved { text += " Every session starts with: \(saved.joined(separator: ", "))." }
        if !output.changed { text += " Nothing changed." }
        return text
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
                        "saved": TrailMCPSchema.boolean(),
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
            "saved": idArray,
            "changed": TrailMCPSchema.boolean(),
            "note": TrailMCPSchema.string(),
        ],
        required: ["enabled", "disabled", "changed", "note"]
    )
}
