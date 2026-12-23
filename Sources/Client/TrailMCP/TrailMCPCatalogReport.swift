import Foundation
import MCP
import TrailClient
import TrailLogging

/// What the stdio server publishes in `tools/list` for one selection, measured in bytes. It is the
/// yardstick for the catalog's budget: the same tools the server publishes, decorated the same way,
/// built without a daemon (no handler runs).
public struct TrailMCPCatalogReport: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public let name: String
        /// UTF-8 bytes of the description string.
        public let descriptionBytes: Int
        /// Bytes of the encoded input schema.
        public let inputSchemaBytes: Int
        /// Bytes of the encoded output schema (0 when the tool has none).
        public let outputSchemaBytes: Int
        /// Bytes of `{name, description, inputSchema}`: the part every client puts in the model's context.
        public let visibleBytes: Int
        /// Bytes of the whole encoded tool, as sent in `tools/list`.
        public let wireBytes: Int
        /// Whether the tool asks Claude Code to load it upfront.
        public let alwaysLoad: Bool
    }

    public struct LargestTool: Codable, Sendable, Equatable {
        public let name: String
        public let visibleBytes: Int
    }

    public let tools: [Entry]
    public let toolCount: Int
    public let visibleBytes: Int
    public let outputSchemaBytes: Int
    public let wireBytes: Int
    public let alwaysLoadCount: Int
    /// Bytes of `{name, description, inputSchema}` of the always-load tools: what Claude Code loads upfront.
    public let alwaysLoadVisibleBytes: Int
    /// UTF-8 bytes of the names of the other tools: Claude Code lists only their names until tool search loads one.
    public let deferredNameBytes: Int
    /// UTF-8 bytes of the server's `instructions` for this selection (with the line on the toolsets that are off).
    public let instructionsBytes: Int
    public let largestVisibleTool: LargestTool?

    public static func make(selection: TrailMCPToolSelection) throws -> TrailMCPCatalogReport {
        // The catalog is built in code and no handler runs, so the client never reaches the daemon.
        let client = TrailClient(clientKind: .mcp)
        let definitions = try TrailMCPToolCatalog.selected(
            client: client,
            environmentDeviceID: nil,
            selection: selection,
            logger: TrailLogger(.mcp, "catalog")
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let entries = try definitions.map { try entry(for: $0.tool, encoder: encoder) }
        let largest = entries.max { $0.visibleBytes < $1.visibleBytes }
        return TrailMCPCatalogReport(
            tools: entries,
            toolCount: entries.count,
            visibleBytes: entries.reduce(0) { $0 + $1.visibleBytes },
            outputSchemaBytes: entries.reduce(0) { $0 + $1.outputSchemaBytes },
            wireBytes: entries.reduce(0) { $0 + $1.wireBytes },
            alwaysLoadCount: entries.filter(\.alwaysLoad).count,
            alwaysLoadVisibleBytes: entries.filter(\.alwaysLoad).reduce(0) { $0 + $1.visibleBytes },
            deferredNameBytes: entries.filter { !$0.alwaysLoad }.reduce(0) { $0 + $1.name.utf8.count },
            instructionsBytes: TrailMCPServer.instructions(
                enabledToolsets: selection.startingToolsets,
                pinned: selection.isPinned
            ).utf8.count,
            largestVisibleTool: largest.map { LargestTool(name: $0.name, visibleBytes: $0.visibleBytes) }
        )
    }

    private static func entry(for tool: Tool, encoder: JSONEncoder) throws -> Entry {
        let visible: Value = .object([
            "name": .string(tool.name),
            "description": tool.description.map(Value.string) ?? .null,
            "inputSchema": tool.inputSchema,
        ])
        return Entry(
            name: tool.name,
            descriptionBytes: tool.description?.utf8.count ?? 0,
            inputSchemaBytes: try encoder.encode(tool.inputSchema).count,
            outputSchemaBytes: try tool.outputSchema.map { try encoder.encode($0).count } ?? 0,
            visibleBytes: try encoder.encode(visible).count,
            wireBytes: try encoder.encode(tool).count,
            alwaysLoad: tool._meta?.fields[TrailMCPToolCatalog.alwaysLoadMetadataKey] == .bool(true)
        )
    }
}
