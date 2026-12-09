import ArgumentParser
import Foundation
import TrailClient
import TrailMCP

struct MCPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Run the Trail MCP server, or inspect its tool catalog.",
        subcommands: [Serve.self, Catalog.self],
        // Registered integrations call `trail mcp`; `--toolset` pins the toolsets of one run.
        defaultSubcommand: Serve.self
    )

    static func makeClient(environment: [String: String]) -> TrailClient {
        TrailClient(
            configuration: .developmentDefault(environment: environment),
            identity: ClientIdentityDetector.mcp()
        )
    }

    struct Selection: ParsableArguments {
        @Option(
            name: .customLong("toolset"),
            parsing: .upToNextOption,
            help: "Pin the MCP toolsets to expose (basic is always on; `all` exposes every tool). Repeat for more. Without it the saved toolsets are used (`trail integrations toolsets get`)."
        )
        var toolsetNames: [String] = []

        @Option(
            name: .customLong("tool"),
            parsing: .upToNextOption,
            help: "Also expose an exact MCP tool name. Repeat for more tools."
        )
        var toolNames: [String] = []

        func resolve() throws -> TrailMCPToolSelection {
            do {
                return try TrailMCPToolSelection(toolsetNames: toolsetNames, toolNames: toolNames)
            } catch {
                throw ValidationError(error.localizedDescription)
            }
        }
    }

    struct Serve: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "serve",
            abstract: "Run the Trail MCP server over standard input and output (the default)."
        )

        @OptionGroup var selection: Selection

        @Option(
            name: .customLong("max-concurrent-calls"),
            help: "Maximum active MCP tool calls before excess calls fail immediately."
        )
        var maximumConcurrentCalls = TrailMCPConfiguration.defaultMaximumConcurrentToolCalls

        mutating func run() async throws {
            guard maximumConcurrentCalls > 0 else {
                throw ValidationError("--max-concurrent-calls must be greater than zero.")
            }
            let environment = ProcessInfo.processInfo.environment
            let client = MCPCommand.makeClient(environment: environment)
            try await TrailMCPService(
                client: client,
                environment: environment,
                selection: try selection.resolve(),
                maximumConcurrentToolCalls: maximumConcurrentCalls
            ).runStdio()
        }
    }

    struct Catalog: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "catalog",
            abstract: "Measure the tools the MCP server publishes, in bytes, without a daemon."
        )

        @OptionGroup var selection: Selection

        @Flag(name: .long, help: "Emit one stable JSON result envelope.")
        var json = false

        mutating func run() async throws {
            let resolved = try selection.resolve()
            let json = json
            try await runCommand(command: "mcp.catalog", json: json) { _, output in
                let report = try TrailMCPCatalogReport.make(selection: resolved)
                try output.success(
                    command: "mcp.catalog",
                    payload: report,
                    json: json,
                    human: Self.humanText(report)
                )
            }
        }

        static func humanText(_ report: TrailMCPCatalogReport) -> String {
            let header = ["tool", "visible", "description", "input", "output", "wire", "alwaysLoad"]
                .joined(separator: "\t")
            let rows = report.tools
                .sorted { lhs, rhs in
                    lhs.visibleBytes == rhs.visibleBytes
                        ? lhs.name < rhs.name : lhs.visibleBytes > rhs.visibleBytes
                }
                .map { tool in
                    [
                        tool.name, "\(tool.visibleBytes)", "\(tool.descriptionBytes)",
                        "\(tool.inputSchemaBytes)", "\(tool.outputSchemaBytes)", "\(tool.wireBytes)",
                        tool.alwaysLoad ? "yes" : "-",
                    ].joined(separator: "\t")
                }
            var totals = [
                "tools: \(report.toolCount)",
                "visible to the model: \(report.visibleBytes) bytes",
                "output schemas (not shown to the model by Claude Code): \(report.outputSchemaBytes) bytes",
                "wire (tools/list): \(report.wireBytes) bytes",
                "alwaysLoad: \(report.alwaysLoadCount) tools, \(report.alwaysLoadVisibleBytes) bytes visible",
                "deferred names (Claude Code lists only these): \(report.deferredNameBytes) bytes",
                "instructions: \(report.instructionsBytes) bytes",
            ]
            if let largest = report.largestVisibleTool {
                totals.append("largest visible tool: \(largest.name) (\(largest.visibleBytes) bytes)")
            }
            return ([header] + rows + [""] + totals).joined(separator: "\n")
        }
    }
}
