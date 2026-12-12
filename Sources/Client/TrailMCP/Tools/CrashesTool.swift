import Foundation
import MCP
import TrailClient

/// The crash collection, as the desktop and `trail crash` read it. Read-only:
/// clearing stays with the person (CLI/desktop).
enum CrashesTool {
    static let toolName = "list_crashes"
    static let maximumWaitSeconds = 30

    /// `environmentDeviceID` (TRAIL_DEVICE) scopes `list` when no deviceId is given; without it,
    /// `list` covers every device.
    /// Published as two tools (`list_crashes`, `get_crash`); the handler below runs both.
    static func definitions(client: any TrailMCPClient, environmentDeviceID: String? = nil) -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
            only: unsplitDefinitions(client: client, environmentDeviceID: environmentDeviceID),
            discriminator: "action",
            into: [
                .readOnly(
                    name: "list_crashes",
                    title: "List Crashes",
                    description: "Lists the crashes Trail saw on the devices (live) and found in the system's reports (history), newest first; every field is what the evidence said. Use it between steps to check nothing crashed, or when an action fails with application_crashed (it carries crashId; read it with get_crash). Filter by deviceId (omitted: TRAIL_DEVICE when set, else every device), applicationId, `since` (a duration like 10m or an ISO 8601 instant); system processes only with includeSystem; limit 1-1000, default 50.",
                    operations: ["list"],
                    removedProperties: ["crashId", "detail", "waitSeconds"]
                ),
                .readOnly(
                    name: "get_crash",
                    title: "Get Crash",
                    description: "Reads one crash by crashId (or a unique start of it). `detail` summary (default: message, exception, first frames) or full (whole crashed thread, exception and JavaScript frames, raw sources). A provisional crash's system report lands seconds later: `waitSeconds` (up to 30) waits for it and returns what there is at the deadline, `completeness` saying which.",
                    operations: ["read"],
                    removedProperties: ["deviceId", "applicationId", "since", "includeSystem", "limit"]
                ),
            ]
        )
    }

    static func unsplitDefinitions(client: any TrailMCPClient, environmentDeviceID: String? = nil) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: toolName,
                    title: "Crashes",
                    description: "The crashes Trail saw on the devices (live) and found in the system's reports (history), newest first; every field is what the evidence said, nothing is guessed. An action or wait that meets a crash already fails with application_crashed and carries crashId; read it here. Action `list` returns summaries (filter by deviceId — omitted, TRAIL_DEVICE when set, else every device — applicationId, `since` as a duration like 10m or an ISO 8601 instant; system processes only with includeSystem; limit 1-1000, default 50) — use it between steps to check nothing crashed. Action `read` returns one crash by crashId (or a unique start of it): `detail` summary (default: message, exception, first frames) or full (whole crashed thread, exception and JavaScript frames, raw sources). A provisional crash's system report lands seconds later: `waitSeconds` (≤ 30) waits for it and returns what there is at the deadline, `completeness` saying which.",
                    inputSchema: inputSchema,
                    annotations: TrailMCPToolSupport.readOnlyAnnotations(title: "Crashes"),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        Arguments.self,
                        from: arguments,
                        allowedKeys: ["action", "deviceId", "applicationId", "since", "includeSystem", "limit", "crashId", "detail", "waitSeconds"]
                    )
                    switch decoded.action {
                    case .list:
                        let query = CrashListQuery(
                            deviceID: try client.deviceFilter(
                                explicitDeviceID: decoded.deviceID, environmentDeviceID: environmentDeviceID
                            ),
                            applicationID: decoded.applicationID,
                            since: try decoded.since.map { try CrashListQuery.since(parsing: $0) },
                            includeSystem: decoded.includeSystem ?? false,
                            limit: decoded.limit
                        )
                        let result = try await client.listCrashes(query)
                        return try respond(
                            text: result.crashes.isEmpty ? "No crashes." : "\(result.crashes.count) crash(es).",
                            output: Output(crashes: result.crashes, metadata: result.metadata)
                        )
                    case .read:
                        guard let crashID = decoded.crashID, !crashID.isEmpty else {
                            throw TrailMCPArgumentError(message: "Missing required argument: crashId.")
                        }
                        let wait = try decoded.waitSeconds.map { seconds -> Duration in
                            guard (0...maximumWaitSeconds).contains(seconds) else {
                                throw TrailMCPArgumentError(message: "waitSeconds is between 0 and \(maximumWaitSeconds).")
                            }
                            return .seconds(seconds)
                        }
                        let result = try await client.readCrash(crashID, detail: decoded.detail ?? .summary, wait: wait)
                        var text = "\(result.summary.id): \(result.summary.kind.rawValue), \(result.summary.completeness.rawValue)"
                        if let headline = result.summary.headline { text += " — \(headline)" }
                        return try respond(
                            text: text,
                            output: Output(crash: result.summary, report: result.report, path: result.path, metadata: result.metadata)
                        )
                    }
                }
            )
        ]
    }

    /// Dates are ISO 8601 strings, as in the CLI.
    private static func respond(text: String, output: Output) throws -> CallTool.Result {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let value = try JSONDecoder().decode(Value.self, from: encoder.encode(output))
        return try TrailMCPResult.success(text: text, output: value)
    }

    private enum Action: String, Decodable, Sendable {
        case list
        case read
    }

    private struct Arguments: Decodable, Sendable {
        let action: Action
        let deviceID: String?
        let applicationID: String?
        let since: String?
        let includeSystem: Bool?
        let limit: Int?
        let crashID: String?
        let detail: CrashDetail?
        let waitSeconds: Int?

        private enum CodingKeys: String, CodingKey {
            case action, since, includeSystem, limit, detail, waitSeconds
            case deviceID = "deviceId"
            case applicationID = "applicationId"
            case crashID = "crashId"
        }
    }

    private struct Output: Codable, Sendable {
        var crashes: [CrashSummary]?
        var crash: CrashSummary?
        var report: CrashReport?
        /// The crash's folder on this Mac; a source's `file` is relative to it.
        var path: String?
        let metadata: ResponseMetadata

        init(
            crashes: [CrashSummary]? = nil,
            crash: CrashSummary? = nil,
            report: CrashReport? = nil,
            path: String? = nil,
            metadata: ResponseMetadata
        ) {
            self.crashes = crashes
            self.crash = crash
            self.report = report
            self.path = path
            self.metadata = metadata
        }
    }

    private static var inputSchema: Value {
        TrailMCPSchema.rootObject(
            properties: TrailMCPToolSupport.inputProperties([
                "action": TrailMCPSchema.string(enum: ["list", "read"]),
                "applicationId": TrailMCPSchema.string(description: "list: only this app's crashes (bundle id / package)."),
                "since": TrailMCPSchema.string(description: "list: only crashes since a duration back (30s, 10m, 2h, 1d) or an ISO 8601 instant."),
                "includeSystem": TrailMCPSchema.boolean(),
                "limit": TrailMCPSchema.integer(minimum: 1, maximum: 1000),
                "crashId": TrailMCPSchema.string(description: "read: a crash id, or a unique start of one."),
                "detail": TrailMCPSchema.string(enum: ["summary", "full"]),
                "waitSeconds": TrailMCPSchema.integer(minimum: 0, maximum: 30),
            ]),
            required: ["action"]
        )
    }

    private static var outputSchema: Value {
        let frame = TrailMCPSchema.object(
            properties: [
                "index": TrailMCPSchema.integer(minimum: 0),
                "image": TrailMCPSchema.string(),
                "symbol": TrailMCPSchema.string(),
                "symbolOffset": TrailMCPSchema.integer(),
                "imageOffset": TrailMCPSchema.integer(minimum: 0),
                "file": TrailMCPSchema.string(),
                "line": TrailMCPSchema.integer(minimum: 0),
                "raw": TrailMCPSchema.string(),
            ],
            required: ["index"]
        )
        let exception = TrailMCPSchema.object(
            properties: [
                "type": TrailMCPSchema.string(),
                "signal": TrailMCPSchema.string(),
                "subtype": TrailMCPSchema.string(),
                "codes": TrailMCPSchema.string(),
                "termination": TrailMCPSchema.string(),
            ],
            required: []
        )
        let kinds = ["signal", "objc_exception", "swift_fatal", "java_exception", "native_signal", "anr", "js_fatal", "unknown"]
        var summaryProperties: [String: Value] = [
            "id": TrailMCPSchema.string(),
            "deviceId": TrailMCPSchema.string(),
            "applicationId": TrailMCPSchema.string(),
            "processName": TrailMCPSchema.string(),
            "pid": TrailMCPSchema.integer(),
            "processRole": TrailMCPSchema.string(enum: ["application", "system"]),
            "discovery": TrailMCPSchema.string(enum: ["live", "history"]),
            "kind": TrailMCPSchema.string(enum: kinds),
            "completeness": TrailMCPSchema.string(enum: ["provisional", "complete"]),
            "pendingReason": TrailMCPSchema.string(enum: ["awaiting_system_report", "system_report_not_found"]),
            "occurredAt": TrailMCPSchema.string(),
            "exception": exception,
            "message": TrailMCPSchema.string(),
            "application": TrailMCPSchema.object(
                properties: ["version": TrailMCPSchema.string(), "build": TrailMCPSchema.string()],
                required: []
            ),
            "frames": TrailMCPSchema.array(items: frame),
        ]
        let required = ["id", "deviceId", "processName", "processRole", "discovery", "kind", "completeness", "occurredAt"]
        let summary = TrailMCPSchema.object(properties: summaryProperties, required: required + ["frames"])
        summaryProperties["frames"] = nil
        let thread = TrailMCPSchema.object(
            properties: [
                "index": TrailMCPSchema.integer(minimum: 0),
                "name": TrailMCPSchema.string(),
                "queue": TrailMCPSchema.string(),
                "frames": TrailMCPSchema.array(items: frame),
            ],
            required: ["frames"]
        )
        let source = TrailMCPSchema.object(
            properties: [
                "kind": TrailMCPSchema.string(enum: ["process_exit", "process_log", "system_report", "crash_buffer", "dropbox", "tombstone"]),
                "reference": TrailMCPSchema.string(),
                "file": TrailMCPSchema.string(),
                "excerpt": TrailMCPSchema.string(),
                "capturedAt": TrailMCPSchema.string(),
                "systemReportId": TrailMCPSchema.string(),
            ],
            required: ["kind", "capturedAt"]
        )
        let report = TrailMCPSchema.object(
            properties: summaryProperties.merging([
                "crashedThread": thread,
                "exceptionFrames": TrailMCPSchema.array(items: frame),
                "javascriptFrames": TrailMCPSchema.array(items: TrailMCPSchema.object(
                    properties: [
                        "functionName": TrailMCPSchema.string(),
                        "url": TrailMCPSchema.string(),
                        "line": TrailMCPSchema.integer(minimum: 0),
                        "column": TrailMCPSchema.integer(minimum: 0),
                        "internal": TrailMCPSchema.boolean(),
                    ],
                    required: []
                )),
                "osVersion": TrailMCPSchema.string(),
                "systemReportId": TrailMCPSchema.string(),
                "sources": TrailMCPSchema.array(items: source),
            ]) { current, _ in current },
            required: required + ["sources"]
        )
        return TrailMCPSchema.rootObject(
            properties: [
                "crashes": TrailMCPSchema.array(items: summary),
                "crash": summary,
                "report": report,
                "path": TrailMCPSchema.string(),
                "metadata": TrailMCPCommonSchemas.responseMetadata,
            ],
            required: ["metadata"]
        )
    }
}
