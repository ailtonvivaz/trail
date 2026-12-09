import MCP
import TrailClient

/// Schema of the element wait condition (D7), shared with `wait_for_element`. The query is the input tools' own schema: one query, one shape.
enum ElementWaitSchemas {
    static var condition: Value {
        TrailMCPSchema.object(
            properties: [
                "query": InputTool.sharedElementQuerySchema,
                "until": TrailMCPSchema.string(
                    description: "appears: one target on screen. disappears: none on screen. actionable: on screen, enabled, not moving, nothing on top. hasText: on screen with value/label/title equal to text.",
                    enum: ElementWaitUntil.allCases.map(\.rawValue)
                ),
                "text": TrailMCPSchema.string(description: "Only with until=hasText."),
            ],
            required: ["query", "until"]
        )
    }
}
