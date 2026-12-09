import MCP
import TrailClient

enum PerformanceTool {
    private static let name = "sample_performance"

    private struct Arguments: Decodable, Sendable {
        let deviceID: String?
        let applicationID: String?
        let processID: Int?

        private enum CodingKeys: String, CodingKey {
            case deviceID = "deviceId"
            case applicationID = "applicationId"
            case processID = "processId"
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
                    title: "Sample Performance",
                    description:
                        "Captures one finite CPU and resident-memory sample for a selected process.",
                    inputSchema: PerformanceSchema.input,
                    annotations: TrailMCPToolSupport.readOnlyAnnotations(
                        title: "Sample Performance"
                    ),
                    outputSchema: PerformanceSchema.output
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        Arguments.self,
                        from: arguments,
                        allowedKeys: ["deviceId", "applicationId", "processId"]
                    )
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )
                    let output = try await client.samplePerformance(
                        deviceID: deviceID,
                        applicationID: decoded.applicationID,
                        processID: decoded.processID
                    )
                    return try TrailMCPResult.success(
                        text: "Captured one Trail performance sample.",
                        output: output
                    )
                }
            )
        ]
    }
}

private enum PerformanceSchema {
    static let input = TrailMCPSchema.rootObject(
        properties: TrailMCPToolSupport.inputProperties([
            "applicationId": TrailMCPSchema.string(),
            "processId": TrailMCPSchema.integer(),
        ])
    )

    static let output = TrailMCPSchema.rootObject(
        properties: [
            "deviceId": TrailMCPSchema.string(),
            "sessionId": TrailMCPSchema.string(),
            "generation": TrailMCPSchema.integer(minimum: 0),
            "capturedAt": TrailMCPSchema.number(),
            "applicationId": TrailMCPSchema.string(),
            "selectedProcessId": TrailMCPSchema.integer(),
            "targetSource": TrailMCPSchema.string(
                enum: [
                    PerformanceTargetSource.explicitProcess,
                    .application,
                    .foreground,
                    .unresolved,
                ].map(\.rawValue)
            ),
            "metrics": metrics,
            "note": TrailMCPSchema.string(),
            "diagnostics": TrailMCPSchema.array(items: safeDiagnostic),
            "metadata": TrailMCPCommonSchemas.responseMetadata,
        ],
        required: [
            "deviceId",
            "sessionId",
            "generation",
            "capturedAt",
            "targetSource",
            "metrics",
            "diagnostics",
            "metadata",
        ]
    )

    private static let metrics = TrailMCPSchema.object(
        properties: [
            "cpuPercent": TrailMCPSchema.number(),
            "residentMemoryBytes": TrailMCPSchema.integer(minimum: 0),
            "memory": memory,
            "process": process,
            "diskIo": diskIO,
            "network": network,
            "frames": frames,
            "hang": hang,
        ]
    )

    private static let memory = TrailMCPSchema.object(
        properties: Dictionary(
            uniqueKeysWithValues: [
                "physicalFootprintBytes", "peakPhysicalFootprintBytes", "virtualMemoryBytes",
                "wiredMemoryBytes", "totalPSSBytes", "javaHeapBytes", "nativeHeapBytes",
                "graphicsBytes", "codeBytes", "stackBytes", "systemBytes",
            ].map { ($0, TrailMCPSchema.integer(minimum: 0)) }
        )
    )

    private static let process = TrailMCPSchema.object(
        properties: [
            "threadCount": TrailMCPSchema.integer(),
            "runningThreadCount": TrailMCPSchema.integer(),
            "fileDescriptorCount": TrailMCPSchema.integer(),
        ]
    )

    private static let diskIO = TrailMCPSchema.object(
        properties: [
            "readBytes": TrailMCPSchema.integer(minimum: 0),
            "writtenBytes": TrailMCPSchema.integer(minimum: 0),
            "readBytesPerSecond": TrailMCPSchema.number(),
            "writtenBytesPerSecond": TrailMCPSchema.number(),
        ]
    )

    private static let network = TrailMCPSchema.object(
        properties: [
            "receivedBytesPerSecond": TrailMCPSchema.number(),
            "sentBytesPerSecond": TrailMCPSchema.number(),
            "openSocketCount": TrailMCPSchema.integer(),
            "establishedConnectionCount": TrailMCPSchema.integer(),
        ]
    )

    private static let frames = TrailMCPSchema.object(
        properties: [
            "jankPercent": TrailMCPSchema.number(),
            "droppedFrameCount": TrailMCPSchema.integer(),
            "totalFrameCount": TrailMCPSchema.integer(),
            "p50Milliseconds": TrailMCPSchema.number(),
            "p90Milliseconds": TrailMCPSchema.number(),
            "p95Milliseconds": TrailMCPSchema.number(),
            "p99Milliseconds": TrailMCPSchema.number(),
            "frameDeadlineMilliseconds": TrailMCPSchema.number(),
            "refreshRateHz": TrailMCPSchema.number(),
        ]
    )

    private static let hang = TrailMCPSchema.object(
        properties: [
            "state": TrailMCPSchema.string(
                enum: [PerformanceHangState.responsive, .stale, .hung].map(\.rawValue)
            ),
            "observedStallMilliseconds": TrailMCPSchema.number(),
            "reasonCode": TrailMCPSchema.string(),
        ],
        required: ["state"]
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
