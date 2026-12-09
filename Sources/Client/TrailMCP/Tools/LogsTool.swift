import MCP
import TrailClient

enum LogsTool {
    private static let name = "get_logs"
    private static let defaultLimit = 50
    private static let defaultLookbackSeconds = 30

    private static let exportName = "export_logs"

    private struct ExportArguments: Decodable, Sendable {
        let deviceID: String?
        let lookbackSeconds: Int?
        let destinationDirectory: String

        private enum CodingKeys: String, CodingKey {
            case deviceID = "deviceId"
            case lookbackSeconds
            case destinationDirectory
        }
    }

    private struct Arguments: Decodable, Sendable {
        let deviceID: String?
        let scope: LogBackfillScope
        let applicationID: String?
        let limit: Int?
        let lookbackSeconds: Int?
        let source: LogSource?

        private enum CodingKeys: String, CodingKey {
            case deviceID = "deviceId"
            case scope
            case applicationID = "applicationId"
            case limit
            case lookbackSeconds
            case source
        }
    }

    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: name,
                    title: "Get Logs",
                    description:
                        "Reads one finite, bounded log backfill for a device or application. For a React Native app with Metro running, entries also include its JavaScript console and uncaught errors (source \"javascript\", with console type and stack); pass source to read one source only (\"javascript\" needs scope \"application\").",
                    inputSchema: LogsSchema.input,
                    annotations: TrailMCPToolSupport.readOnlyAnnotations(title: "Get Logs"),
                    outputSchema: LogsSchema.output
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        Arguments.self,
                        from: arguments,
                        allowedKeys: [
                            "deviceId",
                            "scope",
                            "applicationId",
                            "limit",
                            "lookbackSeconds",
                            "source",
                        ]
                    )
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )
                    let output = try await client.readLogBackfill(
                        deviceID: deviceID,
                        scope: decoded.scope,
                        applicationID: decoded.applicationID,
                        limit: decoded.limit ?? defaultLimit,
                        lookbackSeconds: decoded.lookbackSeconds ?? defaultLookbackSeconds,
                        source: decoded.source
                    )
                    return try TrailMCPResult.success(
                        text: "Read \(output.entries.count) Trail log entries.",
                        // `coverageStart` is a Date: ISO 8601 as the output schema declares it.
                        output: try TrailMCPResult.isoDated(output)
                    )
                }
            ),
            TrailMCPToolDefinition(
                tool: Tool(
                    name: exportName,
                    title: "Export Logs",
                    description:
                        "Writes a physical iPhone's own log archive (.logarchive) into destinationDirectory (absolute path). It takes tens of seconds and can produce hundreds of MB; other devices answer physical_unsupported. get_logs only returns what Trail has already seen of a physical iPhone's log; use this for older lines.",
                    inputSchema: LogsSchema.exportInput,
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Export Logs",
                        destructive: false,
                        idempotent: false
                    ),
                    outputSchema: LogsSchema.exportOutput
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        ExportArguments.self,
                        from: arguments,
                        allowedKeys: ["deviceId", "lookbackSeconds", "destinationDirectory"]
                    )
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )
                    let output = try await client.exportLogArchive(
                        deviceID: deviceID,
                        lookbackSeconds: decoded.lookbackSeconds,
                        destinationDirectory: decoded.destinationDirectory
                    )
                    return try TrailMCPResult.success(
                        text: "Wrote the device log archive to \(output.path).",
                        output: output
                    )
                }
            ),
        ]
    }
}

private enum LogsSchema {
    static let input = TrailMCPSchema.rootObject(
        properties: TrailMCPToolSupport.inputProperties([
            "scope": TrailMCPSchema.string(enum: LogBackfillScope.allCases.map(\.rawValue)),
            "applicationId": TrailMCPSchema.string(),
            "limit": TrailMCPSchema.integer(minimum: 1, maximum: 200),
            "lookbackSeconds": TrailMCPSchema.integer(minimum: 1, maximum: 300),
            "source": TrailMCPSchema.string(enum: LogSource.allCases.map(\.rawValue)),
        ]),
        required: ["scope"]
    )

    static let output = TrailMCPSchema.rootObject(
        properties: [
            "deviceId": TrailMCPSchema.string(),
            "sessionId": TrailMCPSchema.string(),
            "generation": TrailMCPSchema.integer(minimum: 0),
            "scope": TrailMCPSchema.string(enum: LogBackfillScope.allCases.map(\.rawValue)),
            "applicationId": TrailMCPSchema.string(),
            "limit": TrailMCPSchema.integer(),
            "lookbackSeconds": TrailMCPSchema.integer(),
            "source": TrailMCPSchema.string(enum: LogSource.allCases.map(\.rawValue)),
            "entries": TrailMCPSchema.array(items: entry, maximumItems: 200),
            "truncated": TrailMCPSchema.boolean(),
            "droppedLineCount": TrailMCPSchema.integer(minimum: 0),
            "diagnostics": TrailMCPSchema.array(items: safeDiagnostic),
            "coverageStart": TrailMCPSchema.string(),
            "metadata": TrailMCPCommonSchemas.responseMetadata,
        ],
        required: [
            "deviceId",
            "sessionId",
            "generation",
            "scope",
            "limit",
            "lookbackSeconds",
            "entries",
            "truncated",
            "droppedLineCount",
            "diagnostics",
            "metadata",
        ]
    )

    static let exportInput = TrailMCPSchema.rootObject(
        properties: TrailMCPToolSupport.inputProperties([
            "lookbackSeconds": TrailMCPSchema.integer(minimum: 1),
            "destinationDirectory": TrailMCPSchema.string(),
        ]),
        required: ["destinationDirectory"]
    )

    static let exportOutput = TrailMCPSchema.rootObject(
        properties: [
            "path": TrailMCPSchema.string(),
            "bytes": TrailMCPSchema.integer(minimum: 0),
            "durationMilliseconds": TrailMCPSchema.integer(minimum: 0),
            "metadata": TrailMCPCommonSchemas.responseMetadata,
        ],
        required: ["path", "bytes", "durationMilliseconds", "metadata"]
    )

    private static let entry = TrailMCPSchema.object(
        properties: [
            "raw": TrailMCPSchema.string(maximumLength: 256 * 1_024),
            "sourceTimestamp": TrailMCPSchema.string(),
            "sourceLevel": TrailMCPSchema.string(),
            "severity": TrailMCPSchema.string(enum: LogSeverity.allCases.map(\.rawValue)),
            "message": TrailMCPSchema.string(maximumLength: 128 * 1_024),
            "tag": TrailMCPSchema.string(),
            "process": TrailMCPSchema.string(),
            "subsystem": TrailMCPSchema.string(),
            "category": TrailMCPSchema.string(),
            "processId": TrailMCPSchema.integer(),
            "threadId": TrailMCPSchema.integer(),
            "source": TrailMCPSchema.string(enum: LogSource.allCases.map(\.rawValue)),
            "javascript": javascript,
        ],
        required: ["raw", "severity", "message", "source"]
    )

    private static let javascript = TrailMCPSchema.object(
        properties: [
            "consoleType": TrailMCPSchema.string(),
            "isException": TrailMCPSchema.boolean(),
            "stack": TrailMCPSchema.array(items: stackFrame, maximumItems: 32),
        ],
        required: ["isException", "stack"]
    )

    private static let stackFrame = TrailMCPSchema.object(
        properties: [
            "functionName": TrailMCPSchema.string(),
            "url": TrailMCPSchema.string(),
            "line": TrailMCPSchema.integer(),
            "column": TrailMCPSchema.integer(),
            "internal": TrailMCPSchema.boolean(),
        ],
        required: ["internal"]
    )

    private static let safeDiagnostic = TrailMCPSchema.object(
        properties: [
            "code": TrailMCPSchema.string(),
            "message": TrailMCPSchema.string(),
            "fields": TrailMCPSchema.array(items: errorDetail),
        ],
        required: ["code", "message", "fields"]
    )

    private static let errorDetail = TrailMCPSchema.object(
        properties: [
            "key": TrailMCPSchema.string(),
            "value": TrailMCPSchema.string(),
        ],
        required: ["key", "value"]
    )
}
