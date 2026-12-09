import MCP
import Testing

@testable import TrailMCP

extension Array where Element == TrailMCPToolDefinition {
    /// The published tool with this name.
    func named(_ name: String) -> TrailMCPToolDefinition? {
        first { $0.tool.name == name }
    }

    /// One definition that sends each call to the published tool accepting its operation (or
    /// `action`), so per-operation tests keep covering every operation of a tool that is published
    /// as several tools, through each split's own guard. A call naming no operation, or one no tool
    /// accepts, goes to the tool with the source's own name (the shortest), as a client calling
    /// that name would.
    var routed: TrailMCPToolDefinition? {
        guard let first else { return nil }
        let definitions = self
        // Arguments are valid when some published tool accepts them.
        let inputSchema: Value = .object([
            "anyOf": .array(definitions.map(\.tool.inputSchema))
        ])
        let tool = Tool(
            name: first.tool.name,
            title: first.tool.title,
            description: first.tool.description,
            inputSchema: inputSchema,
            annotations: first.tool.annotations,
            outputSchema: .object([
                "anyOf": .array(definitions.compactMap(\.tool.outputSchema))
            ])
        )
        return TrailMCPToolDefinition(
            tool: tool,
            handler: { arguments in
                let discriminator = arguments["action"] != nil ? "action" : "operation"
                let accepting = definitions.first { definition in
                    guard case .string(let operation)? = arguments[discriminator] else { return false }
                    return TrailMCPToolSplitter.operations(
                        in: definition.tool.inputSchema,
                        discriminator: discriminator
                    ).contains(operation)
                }
                let base = definitions.min { $0.tool.name.count < $1.tool.name.count }
                let target = accepting ?? base ?? first
                let result = try await target.handler(arguments)
                // Each published tool's own output schema holds for what it returns.
                if result.isError != true, let output = result.structuredContent,
                    let schema = target.tool.outputSchema
                {
                    let violations = TrailMCPSchemaConformance.violations(of: output, against: schema)
                    if !violations.isEmpty {
                        Issue.record("\(target.tool.name) output violates its schema: \(violations)")
                    }
                }
                return result
            }
        )
    }
}
