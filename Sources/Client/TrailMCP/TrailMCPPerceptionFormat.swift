import MCP
import TrailClient

/// How `snapshot` and the input-tool receipt hand the screen to the model.
///
/// Claude Code shows the model only `structuredContent` and Codex shows both it and the text. So the screen travels in
/// the structure — the `ScreenBrief`: compact lines by default, the elements on `format: full` —
/// and the text is one summary line, never the screen a second time.
enum TrailMCPPerceptionFormat {
    static let inputSchema = TrailMCPSchema.string(
        description:
            "compact (default): one line per element (`e12 button \"Pay\" #pay [disabled]`) plus state. full: the elements as JSON with frames and stable IDs.",
        enum: PerceptionFormat.allCases.map(\.rawValue)
    )

    /// The root schema of `snapshot`: the brief screen.
    static var rootOutputSchema: Value { TrailMCPSchema.asRoot(briefScreenSchema) }

    /// A snapshot as the `ScreenBrief` in `format`.
    static func structured(_ snapshot: PerceptionSnapshot, format: PerceptionFormat) throws -> Value {
        try TrailMCPResult.isoDated(ScreenBrief(snapshot, format: format))
    }

    /// The screen of a brief answer (`ScreenBrief`): lines by default, the snapshot elements on
    /// `format: full`. A key at its default value is absent, so only `app` is required.
    static let briefScreenSchema: Value = TrailMCPSchema.object(
        properties: [
            "app": TrailMCPSchema.string(),
            "presence": TrailMCPSchema.string(enum: ApplicationPresence.allCases.map(\.rawValue)),
            "screenReader": TrailMCPSchema.string(enum: ScreenReaderKind.allCases.map(\.rawValue)),
            "keyboard": TrailMCPSchema.boolean(),
            "readiness": TrailMCPSchema.string(enum: PerceptionReadiness.allCases.map(\.rawValue)),
            "truncated": TrailMCPSchema.boolean(),
            "omitted": TrailMCPSchema.integer(minimum: 1),
            "lines": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "elements": TrailMCPCommonSchemas.agentPerceptionSnapshotProperties["elements"]
                ?? TrailMCPSchema.array(items: .object([:])),
        ],
        required: ["app"]
    )

    /// An input receipt as the `ActionBrief` in `format`.
    static func structured(_ receipt: ActionReceipt, format: PerceptionFormat) throws -> Value {
        try TrailMCPResult.isoDated(ActionBrief(receipt, format: format))
    }

    static func summary(_ snapshot: PerceptionSnapshot) -> String {
        PerceptionCompactRenderer.summary(snapshot)
    }
}
