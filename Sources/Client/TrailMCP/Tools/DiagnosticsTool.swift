import Foundation
import MCP
import TrailClient

/// Diagnostics over MCP: the same archive as `trail diagnostics export`, for an agent helping
/// someone whose Trail misbehaves. It never starts the daemon.
enum DiagnosticsTool {
    private struct Arguments: Decodable, Sendable {
        let path: String?
        let note: String?
    }

    static func definitions(client: any TrailMCPClient) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "export_diagnostics",
                    title: "Export Diagnostics",
                    description:
                        "Writes one .zip to send to whoever supports Trail, same as `trail diagnostics export`: in a release build, only Trail: its log files, the recent errors in them, and typed facts (versions, states, ids, counts) about this Mac's toolchain (macOS, Xcode, CoreSimulator, runtimes), the daemon, its devices and Trail's own crashes of the last 7 days; no app name or id, project path, URL, device name, screen text or tool output. A development build holds everything: also the unified log's Trail lines of the last hour, raw tool output and crash reports. It never starts the daemon and never includes its token, device credentials or app data. `note` is the user's description of the problem, saved as description.txt. `path` is an absolute .zip path or an existing folder (a dated name is used); without it the archive goes to Trail's data folder. An existing file is never replaced. Returns the archive's path and what each section holds.",
                    inputSchema: TrailMCPSchema.rootObject(
                        properties: [
                            "path": TrailMCPSchema.string(
                                description: "Absolute path of the .zip to write, or of an existing folder to write it into."
                            ),
                            "note": TrailMCPSchema.string(
                                description: "The user's description of the problem, in their words."
                            ),
                        ]
                    ),
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Export Diagnostics",
                        destructive: false,
                        idempotent: false
                    ),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        Arguments.self,
                        from: arguments,
                        allowedKeys: ["path", "note"]
                    )
                    let destination = try decoded.path.map { path in
                        guard path.hasPrefix("/") else {
                            throw TrailMCPArgumentError(message: "path must be absolute.")
                        }
                        return URL(fileURLWithPath: path).standardizedFileURL
                    }
                    let export = try await client.exportDiagnostics(to: destination, note: decoded.note)
                    return try TrailMCPResult.success(text: summary(export), output: export)
                }
            )
        ]
    }

    static func summary(_ export: DiagnosticsExport) -> String {
        let missing = export.sections.filter { $0.status == .failed }.map(\.name)
        let tail = missing.isEmpty ? "" : " Failed sections: \(missing.joined(separator: ", "))."
        return "Wrote \(export.path) (\(export.sizeBytes) bytes).\(tail)"
    }

    private static let outputSchema = TrailMCPSchema.rootObject(
        properties: [
            "path": TrailMCPSchema.string(),
            "sizeBytes": TrailMCPSchema.integer(minimum: 0),
            "sections": TrailMCPSchema.array(
                items: TrailMCPSchema.object(
                    properties: [
                        "name": TrailMCPSchema.string(),
                        "status": TrailMCPSchema.string(enum: ["collected", "skipped", "failed"]),
                        "detail": TrailMCPSchema.string(),
                    ],
                    required: ["name", "status"]
                )
            ),
        ],
        required: ["path", "sizeBytes", "sections"]
    )
}
