import Foundation
import MCP
import Testing
import TrailClient
import TrailLogging

@testable import TrailMCP

@Suite("TrailMCP catalog report")
struct TrailMCPCatalogReportTests {
    @Test("basic toolset reports 39 tools, six loaded upfront, with totals equal to the rows")
    func basicReport() throws {
        let report = try TrailMCPCatalogReport.make(selection: .init(toolsets: [.basic]))

        #expect(report.toolCount == 39)
        #expect(report.tools.count == 39)
        #expect(report.alwaysLoadCount == 6)
        #expect(report.tools.filter(\.alwaysLoad).map(\.name).sorted() == TrailMCPToolCatalog.alwaysLoadToolNames.sorted())
        #expect(report.visibleBytes == report.tools.map(\.visibleBytes).reduce(0, +))
        #expect(report.outputSchemaBytes == report.tools.map(\.outputSchemaBytes).reduce(0, +))
        #expect(report.wireBytes == report.tools.map(\.wireBytes).reduce(0, +))
        #expect(
            report.instructionsBytes
                == TrailMCPServer.instructions(enabledToolsets: [.basic], pinned: true).utf8.count
        )
        #expect(report.alwaysLoadVisibleBytes == report.tools.filter(\.alwaysLoad).reduce(0) { $0 + $1.visibleBytes })
        let largest = try #require(report.largestVisibleTool)
        #expect(largest.visibleBytes == report.tools.map(\.visibleBytes).max())
        #expect(report.tools.contains { $0.name == largest.name })
    }

    @Test("visible bytes match the tools the server publishes")
    func visibleBytesMatchPublishedTools() throws {
        let selection = TrailMCPToolSelection(toolsets: [.basic])
        let report = try TrailMCPCatalogReport.make(selection: selection)
        let published = try TrailMCPToolCatalog.selected(
            client: TrailClient(clientKind: .mcp),
            environmentDeviceID: nil,
            selection: selection,
            logger: TrailLogger(.mcp, "tests")
        ).map(\.tool)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let visible = try published.reduce(0) { total, tool in
            let value: Value = .object([
                "name": .string(tool.name),
                "description": tool.description.map(Value.string) ?? .null,
                "inputSchema": tool.inputSchema,
            ])
            return total + (try encoder.encode(value).count)
        }
        #expect(report.visibleBytes == visible)
        #expect(report.tools.map(\.name) == published.map(\.name))
        for (entry, tool) in zip(report.tools, published) {
            #expect(entry.descriptionBytes == (tool.description?.utf8.count ?? 0))
            #expect(entry.wireBytes == (try encoder.encode(tool).count))
        }
    }

    @Test("an exact tool joins the toolsets and an unknown one is rejected")
    func selection() throws {
        let report = try TrailMCPCatalogReport.make(
            selection: .init(toolsets: [.basic], toolNames: ["get_logs"])
        )
        #expect(report.toolCount == 40)
        #expect(report.tools.filter(\.alwaysLoad).count == 6)

        #expect(throws: TrailMCPToolSelectionError.unknownTool("unknown_tool")) {
            _ = try TrailMCPCatalogReport.make(selection: .init(toolNames: ["unknown_tool"]))
        }
    }
}
