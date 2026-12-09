import Foundation
import TrailLogging
import TrailClient

public enum TrailMCPConfiguration {
    public static let defaultMaximumConcurrentToolCalls = 8
}

/// Which tools a server publishes: the enabled toolsets plus explicit tool names.
///
/// `toolsets == nil` and `includesAll == false` means "follow the saved toolsets of the daemon"
/// (read at startup and on every change). `--toolset` on the command line pins them for the session.
public struct TrailMCPToolSelection: Equatable, Sendable {
    /// Follow the daemon's toolsets, no extra tools.
    public static let `default` = TrailMCPToolSelection()

    /// The toolsets this session is pinned to (always including `basic`); nil follows the daemon.
    public let toolsets: Set<TrailToolset>?
    /// Every tool of the catalog (`--toolset all`).
    public let includesAll: Bool
    public let toolNames: [String]

    /// Whether the command line fixed the toolsets, so the daemon's are not read.
    public var isPinned: Bool { toolsets != nil || includesAll }

    public init(
        toolsets: Set<TrailToolset>? = nil,
        includesAll: Bool = false,
        toolNames: [String] = []
    ) {
        self.toolsets = toolsets.map { $0.union([.basic]) }
        self.includesAll = includesAll
        self.toolNames = Self.unique(toolNames)
    }

    /// The toolsets a pinned session starts with: every one for `all`, else the named ones; a session
    /// that follows the daemon starts with the default until the daemon answers.
    var startingToolsets: Set<TrailToolset> {
        includesAll ? Set(TrailToolset.allCases) : (toolsets ?? TrailToolsetSettings.default.enabled)
    }

    private static func unique<Element: Hashable>(_ elements: [Element]) -> [Element] {
        var seen: Set<Element> = []
        return elements.filter { seen.insert($0).inserted }
    }
}

public enum TrailMCPToolSelectionError: LocalizedError, Equatable, Sendable {
    case unknownToolset(String)
    case unknownTool(String)

    public var errorDescription: String? {
        switch self {
        case .unknownToolset(let toolset):
            return "Unknown Trail MCP toolset '\(toolset)'. Available toolsets: \(TrailMCPToolsets.ids), or all."
        case .unknownTool(let tool):
            return "Unknown Trail MCP tool '\(tool)'."
        }
    }
}

extension TrailMCPToolSelection {
    /// `all` selects every tool; other names are toolset ids. No names follow the daemon's toolsets.
    public init(toolsetNames: [String], toolNames: [String] = []) throws {
        var toolsets: Set<TrailToolset> = []
        var includesAll = false
        for name in toolsetNames {
            if name == "all" {
                includesAll = true
            } else if let toolset = TrailToolset(rawValue: name) {
                toolsets.insert(toolset)
            } else {
                throw TrailMCPToolSelectionError.unknownToolset(name)
            }
        }
        self.init(
            toolsets: toolsetNames.isEmpty ? nil : toolsets,
            includesAll: includesAll,
            toolNames: toolNames
        )
    }
}

extension TrailMCPToolCatalog {
    /// The catalog filtered by the selection. A selection that follows the daemon is read here as
    /// `basic` only: there is no daemon in this call (the server reads it at startup).
    static func selected(
        client: any TrailMCPClient,
        environmentDeviceID: String?,
        selection: TrailMCPToolSelection,
        logger: TrailLogger
    ) throws -> [TrailMCPToolDefinition] {
        let definitions = current(
            client: client,
            environmentDeviceID: environmentDeviceID,
            logger: logger
        )
        try validate(selection, in: definitions)
        return published(
            definitions,
            selection: selection,
            enabled: selection.startingToolsets
        )
    }

    /// Throws for an explicit tool name the catalog does not have.
    static func validate(
        _ selection: TrailMCPToolSelection,
        in definitions: [TrailMCPToolDefinition]
    ) throws {
        let knownNames = Set(definitions.map(\.tool.name))
        for toolName in selection.toolNames where !knownNames.contains(toolName) {
            throw TrailMCPToolSelectionError.unknownTool(toolName)
        }
    }

    /// The tools of `enabled` toolsets (`basic` always) plus the selection's explicit tools, in
    /// catalog order; every tool for `includesAll`.
    static func published(
        _ definitions: [TrailMCPToolDefinition],
        selection: TrailMCPToolSelection,
        enabled: Set<TrailToolset>
    ) -> [TrailMCPToolDefinition] {
        if selection.includesAll { return definitions }
        var names = Set(selection.toolNames)
        for toolset in enabled.union([.basic]) {
            names.formUnion(toolset.toolNames)
        }
        return definitions.filter { names.contains($0.tool.name) }
    }

    /// The six tools Claude Code loads upfront (`anthropic/alwaysLoad`) instead of behind tool search.
    static let alwaysLoadToolNames = ["snapshot", "tap", "type_text", "swipe", "scroll", "list_devices"]
}
