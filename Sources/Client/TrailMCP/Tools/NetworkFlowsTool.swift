import MCP
import TrailClient

enum NetworkFlowsTool {
    private struct Arguments: Decodable, Sendable {
        let operation: NetworkFlowQueryOperation
        let deviceID: String?
        let trafficID: String
        let flowID: String?
        let limit: Int?
        let host: String?
        let method: String?
        let status: String?
        let route: String?

        private enum CodingKeys: String, CodingKey {
            case operation
            case deviceID = "deviceId"
            case trafficID = "trafficId"
            case flowID = "flowId"
            case limit, host, method, status, route
        }
    }

    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        [TrailMCPToolDefinition(
            tool: Tool(
                name: "list_network_flows",
                title: "List Network flows",
                description:
                    "Lists recent flow summaries, reads one redacted flow, or reports body-schema availability from the daemon's finite traffic ring.",
                inputSchema: inputSchema,
                annotations: TrailMCPToolSupport.readOnlyAnnotations(title: "List Network flows"),
                outputSchema: outputSchema
            ),
            handler: { arguments in
                let decoded = try TrailMCPArgumentDecoder.decode(
                    Arguments.self,
                    from: arguments,
                    allowedKeys: [
                        "operation", "deviceId", "trafficId", "flowId", "limit",
                        "host", "method", "status", "route",
                    ]
                )
                guard (decoded.operation == .list) == (decoded.flowID == nil) else {
                    throw TrailMCPArgumentError(
                        message: "Network flowId is required for detail/schema and forbidden for list."
                    )
                }
                let limit = decoded.limit ?? 20
                guard (1 ... 100).contains(limit) else {
                    throw TrailMCPArgumentError(message: "Network flow limit must be between 1 and 100.")
                }
                let filter = NetworkFlowQueryFilter(
                    host: decoded.host,
                    method: decoded.method,
                    status: decoded.status,
                    route: decoded.route
                )
                guard decoded.operation == .list || filter.isEmpty else {
                    throw TrailMCPArgumentError(
                        message: "Network host, method, status and route filters apply only to list."
                    )
                }
                do { try filter.validate() } catch let error as TrailClientError {
                    throw TrailMCPArgumentError(message: error.message)
                }
                // The traffic id identifies its device: without an explicit or environment
                // device the daemon resolves it, so no device selection can fail first.
                let deviceID = try client.deviceFilter(
                    explicitDeviceID: decoded.deviceID, environmentDeviceID: environmentDeviceID
                )
                let result = try await client.queryNetworkFlows(
                    deviceID: deviceID,
                    trafficID: decoded.trafficID,
                    operation: decoded.operation,
                    flowID: decoded.flowID,
                    limit: limit,
                    filter: filter
                )
                return try TrailMCPResult.success(
                    text: "Read \(result.flows.count) retained Network flow(s).",
                    output: result
                )
            }
        )]
    }

    private static let inputSchema = TrailMCPSchema.rootOneOf([
        operationInput(.list, includeFlowID: false),
        operationInput(.detail, includeFlowID: true),
        operationInput(.schema, includeFlowID: true),
    ])

    private static func operationInput(
        _ operation: NetworkFlowQueryOperation,
        includeFlowID: Bool
    ) -> Value {
        var properties = TrailMCPToolSupport.inputProperties([
            "operation": TrailMCPSchema.constantString(operation.rawValue),
            "trafficId": TrailMCPSchema.string(),
            "limit": TrailMCPSchema.integer(minimum: 1, maximum: 100),
        ])
        if includeFlowID {
            properties["flowId"] = TrailMCPSchema.string()
        } else {
            // Filters narrow the whole retained ring before `limit` keeps the newest matches.
            properties["host"] = TrailMCPSchema.string(
                description: "Only flows whose URL host contains this text (case-insensitive)."
            )
            properties["method"] = TrailMCPSchema.string(
                description: "Only flows with this HTTP method (case-insensitive)."
            )
            properties["status"] = TrailMCPSchema.string(
                description: "Only flows with this status: a code (404) or a class (4xx). Flows without a response never match."
            )
            properties["route"] = TrailMCPSchema.string(
                description: "Only flows whose URL path contains this text (case-sensitive)."
            )
        }
        return TrailMCPSchema.object(
            properties: properties,
            required: includeFlowID
                ? ["operation", "trafficId", "flowId"]
                : ["operation", "trafficId"]
        )
    }

    private static let outputSchema = TrailMCPSchema.rootObject(
        properties: [
            "deviceId": TrailMCPSchema.string(),
            "trafficId": TrailMCPSchema.string(),
            "operation": TrailMCPSchema.string(
                enum: NetworkFlowQueryOperation.allCases.map(\.rawValue)
            ),
            "active": TrailMCPSchema.boolean(),
            "droppedEventCount": TrailMCPSchema.integer(minimum: 0),
            "flows": TrailMCPSchema.array(items: flowSummary, maximumItems: 100),
            "events": TrailMCPSchema.array(items: eventDetail, maximumItems: 4),
            "schemas": TrailMCPSchema.array(items: bodySchema, maximumItems: 2),
            "metadata": TrailMCPCommonSchemas.responseMetadata,
        ],
        required: [
            "deviceId", "trafficId", "operation", "active", "droppedEventCount",
            "flows", "events", "schemas", "metadata",
        ]
    )

    private static let flowSummary = TrailMCPSchema.object(
        properties: [
            "flowId": TrailMCPSchema.string(),
            "observedAt": TrailMCPSchema.string(),
            "method": TrailMCPSchema.string(),
            "url": TrailMCPSchema.string(),
            "status": TrailMCPSchema.integer(minimum: 100, maximum: 599),
            "eventKinds": TrailMCPSchema.array(
                items: TrailMCPSchema.string(enum: NetworkEventKind.allCases.map(\.rawValue)),
                maximumItems: 4
            ),
        ],
        required: ["flowId", "observedAt", "eventKinds"]
    )

    private static let eventDetail = TrailMCPSchema.object(
        properties: [
            "kind": TrailMCPSchema.string(enum: NetworkEventKind.allCases.map(\.rawValue)),
            "observedAt": TrailMCPSchema.string(),
            "monotonicNanoseconds": TrailMCPSchema.integer(minimum: 0),
            "method": TrailMCPSchema.string(),
            "url": TrailMCPSchema.string(),
            "status": TrailMCPSchema.integer(minimum: 100, maximum: 599),
            "statusText": TrailMCPSchema.string(),
            "body": TrailMCPSchema.object(properties: [
                "byteCount": TrailMCPSchema.integer(minimum: 0),
                "capturedByteCount": TrailMCPSchema.integer(minimum: 0),
                "truncated": TrailMCPSchema.boolean(),
                "contentType": TrailMCPSchema.string(),
                "reference": TrailMCPSchema.object(
                    properties: [
                        "sha256": TrailMCPSchema.string(),
                        "byteCount": TrailMCPSchema.integer(minimum: 0),
                        "capturedCount": TrailMCPSchema.integer(minimum: 0),
                        "mediaType": TrailMCPSchema.string(),
                        "charset": TrailMCPSchema.string(),
                        "contentEncoding": TrailMCPSchema.string(),
                        "filename": TrailMCPSchema.string(),
                        "truncated": TrailMCPSchema.boolean(),
                    ],
                    required: ["sha256", "byteCount", "capturedCount", "truncated"]
                ),
            ], required: ["byteCount", "capturedByteCount", "truncated"]),
            "timing": TrailMCPSchema.object(properties: [
                "totalMilliseconds": TrailMCPSchema.number(minimum: 0),
                "phases": TrailMCPSchema.array(
                    items: TrailMCPSchema.object(properties: [
                        "kind": TrailMCPSchema.string(enum: ["upload", "wait", "download"]),
                        "startMilliseconds": TrailMCPSchema.number(minimum: 0),
                        "durationMilliseconds": TrailMCPSchema.number(minimum: 0),
                    ], required: ["kind", "startMilliseconds", "durationMilliseconds"]),
                    maximumItems: 8
                ),
            ], required: ["phases"]),
            "failureStage": TrailMCPSchema.string(
                enum: NetworkFailureStage.allCases.map(\.rawValue)
            ),
            "failureKind": TrailMCPSchema.string(
                enum: NetworkFailureKind.allCases.map(\.rawValue)
            ),
            "errorCode": TrailMCPSchema.string(),
            "errorMessage": TrailMCPSchema.string(),
        ],
        required: ["kind", "observedAt"]
    )

    private static let bodySchema = TrailMCPSchema.object(
        properties: [
            "direction": TrailMCPSchema.string(enum: NetworkBodyDirection.allCases.map(\.rawValue)),
            "contentType": TrailMCPSchema.string(),
            "schemaAvailable": TrailMCPSchema.boolean(),
            "reason": TrailMCPSchema.constantString("body_not_retained"),
        ],
        required: ["direction", "schemaAvailable", "reason"]
    )
}
