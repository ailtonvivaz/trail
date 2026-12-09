import MCP
import TrailClient

enum AppDataTool {
    private static let name = "get_app_data"
    private static let defaultOffset = 0
    private static let defaultLimit = 50
    private static let defaultIncludeInternal = false

    private enum Operation: String, Decodable, Sendable {
        case sources
        case content
        case table
    }

    private struct OperationEnvelope: Decodable, Sendable {
        let operation: Operation
    }

    private struct SourcesArguments: Decodable, Sendable {
        let operation: Operation
        let deviceID: String?
        let applicationID: String

        private enum CodingKeys: String, CodingKey {
            case operation
            case deviceID = "deviceId"
            case applicationID = "applicationId"
        }
    }

    private struct ContentArguments: Decodable, Sendable {
        let operation: Operation
        let deviceID: String?
        let applicationID: String
        let sourceID: String

        private enum CodingKeys: String, CodingKey {
            case operation
            case deviceID = "deviceId"
            case applicationID = "applicationId"
            case sourceID = "sourceId"
        }
    }

    private struct TableArguments: Decodable, Sendable {
        let operation: Operation
        let deviceID: String?
        let applicationID: String
        let sourceID: String
        let table: String
        let offset: Int?
        let limit: Int?
        let includeInternal: Bool?

        private enum CodingKeys: String, CodingKey {
            case operation
            case deviceID = "deviceId"
            case applicationID = "applicationId"
            case sourceID = "sourceId"
            case table
            case offset
            case limit
            case includeInternal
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
                    title: "Get app data",
                    description:
                        "Lists the data sources of an application (sources) and reads one as bounded, read-only content or table rows (content, table).",
                    inputSchema: AppDataSchema.input,
                    annotations: TrailMCPToolSupport.readOnlyAnnotations(
                        title: "Get app data"
                    ),
                    outputSchema: AppDataSchema.output
                ),
                handler: { arguments in
                    let operation = try decodeOperation(arguments)
                    switch operation {
                    case .sources:
                        let decoded = try decodeSources(arguments)
                        let deviceID = try selectedDevice(
                            decoded.deviceID,
                            environmentDeviceID: environmentDeviceID,
                            client: client
                        )
                        let output = try await client.listAppDataSources(
                            deviceID: deviceID,
                            applicationID: decoded.applicationID
                        )
                        return try TrailMCPResult.success(
                            text: "Found \(output.sources.count) Trail App Data sources.",
                            output: output
                        )

                    case .content:
                        let decoded = try decodeContent(arguments)
                        let deviceID = try selectedDevice(
                            decoded.deviceID,
                            environmentDeviceID: environmentDeviceID,
                            client: client
                        )
                        let output = try await client.readAppDataContent(
                            deviceID: deviceID,
                            applicationID: decoded.applicationID,
                            sourceID: decoded.sourceID
                        )
                        return try TrailMCPResult.success(
                            text: "Read Trail App Data source \(output.sourceID).",
                            output: output
                        )

                    case .table:
                        let decoded = try decodeTable(arguments)
                        let deviceID = try selectedDevice(
                            decoded.deviceID,
                            environmentDeviceID: environmentDeviceID,
                            client: client
                        )
                        let output = try await client.readAppDataTable(
                            deviceID: deviceID,
                            applicationID: decoded.applicationID,
                            sourceID: decoded.sourceID,
                            table: decoded.table,
                            offset: decoded.offset ?? defaultOffset,
                            limit: decoded.limit ?? defaultLimit,
                            includeInternal: decoded.includeInternal ?? defaultIncludeInternal
                        )
                        return try TrailMCPResult.success(
                            text: "Read \(output.rows.count) Trail App Data table rows.",
                            output: output
                        )
                    }
                }
            )
        ]
    }

    private static func decodeOperation(_ arguments: [String: Value]) throws -> Operation {
        let envelope = try TrailMCPArgumentDecoder.decode(
            OperationEnvelope.self,
            from: arguments,
            allowedKeys: [
                "operation",
                "deviceId",
                "applicationId",
                "sourceId",
                "table",
                "offset",
                "limit",
                "includeInternal",
            ]
        )
        return envelope.operation
    }

    private static func decodeSources(_ arguments: [String: Value]) throws -> SourcesArguments {
        try TrailMCPArgumentDecoder.decode(
            SourcesArguments.self,
            from: arguments,
            allowedKeys: ["operation", "deviceId", "applicationId"]
        )
    }

    private static func decodeContent(_ arguments: [String: Value]) throws -> ContentArguments {
        try TrailMCPArgumentDecoder.decode(
            ContentArguments.self,
            from: arguments,
            allowedKeys: ["operation", "deviceId", "applicationId", "sourceId"]
        )
    }

    private static func decodeTable(_ arguments: [String: Value]) throws -> TableArguments {
        try TrailMCPArgumentDecoder.decode(
            TableArguments.self,
            from: arguments,
            allowedKeys: [
                "operation",
                "deviceId",
                "applicationId",
                "sourceId",
                "table",
                "offset",
                "limit",
                "includeInternal",
            ]
        )
    }

    private static func selectedDevice(
        _ explicitDeviceID: String?,
        environmentDeviceID: String?,
        client: any TrailMCPClient
    ) throws -> String {
        try TrailMCPToolSupport.selectedDevice(
            explicitDeviceID: explicitDeviceID,
            environmentDeviceID: environmentDeviceID,
            client: client
        )
    }
}

private enum AppDataSchema {
    static let input = TrailMCPSchema.rootOneOf([
        inputVariant(
            operation: "sources",
            properties: ["applicationId": TrailMCPSchema.string()],
            required: ["applicationId"]
        ),
        inputVariant(
            operation: "content",
            properties: [
                "applicationId": TrailMCPSchema.string(),
                "sourceId": TrailMCPSchema.string(),
            ],
            required: ["applicationId", "sourceId"]
        ),
        inputVariant(
            operation: "table",
            properties: [
                "applicationId": TrailMCPSchema.string(),
                "sourceId": TrailMCPSchema.string(),
                "table": TrailMCPSchema.string(),
                "offset": TrailMCPSchema.integer(minimum: 0),
                "limit": TrailMCPSchema.integer(minimum: 1, maximum: 100),
                "includeInternal": TrailMCPSchema.boolean(),
            ],
            required: ["applicationId", "sourceId", "table"]
        ),
    ])

    static let output = TrailMCPSchema.rootAnyOf([
        sourceList,
        contentResult,
        tableResult,
    ])

    private static func inputVariant(
        operation: String,
        properties: [String: Value],
        required: [String]
    ) -> Value {
        TrailMCPSchema.object(
            properties: TrailMCPToolSupport.inputProperties(
                ["operation": TrailMCPSchema.constantString(operation)]
                    .merging(properties) { _, replacement in replacement }
            ),
            required: ["operation"] + required
        )
    }

    private static let sourceList = TrailMCPSchema.object(
        properties: [
            "deviceId": TrailMCPSchema.string(),
            "sessionId": TrailMCPSchema.string(),
            "generation": TrailMCPSchema.integer(minimum: 0),
            "applicationId": TrailMCPSchema.string(),
            "sources": TrailMCPSchema.array(items: source),
            "note": TrailMCPSchema.string(),
            "truncated": TrailMCPSchema.boolean(),
            "metadata": TrailMCPCommonSchemas.responseMetadata,
        ],
        required: [
            "deviceId",
            "sessionId",
            "generation",
            "applicationId",
            "sources",
            "truncated",
            "metadata",
        ]
    )

    private static let source = TrailMCPSchema.object(
        properties: [
            "kind": TrailMCPSchema.string(enum: AppDataSourceKind.allCases.map(\.rawValue)),
            "name": TrailMCPSchema.string(),
            "sourceId": TrailMCPSchema.string(),
        ],
        required: ["kind", "name", "sourceId"]
    )

    private static let contentResult = TrailMCPSchema.object(
        properties: [
            "deviceId": TrailMCPSchema.string(),
            "sessionId": TrailMCPSchema.string(),
            "generation": TrailMCPSchema.integer(minimum: 0),
            "applicationId": TrailMCPSchema.string(),
            "sourceId": TrailMCPSchema.string(),
            "kind": TrailMCPSchema.string(
                enum: [AppDataContentKind.keyValue, .tables].map(\.rawValue)
            ),
            "groups": TrailMCPSchema.array(items: group),
            "tables": TrailMCPSchema.array(items: table),
            "note": TrailMCPSchema.string(),
            "truncated": TrailMCPSchema.boolean(),
            "metadata": TrailMCPCommonSchemas.responseMetadata,
        ],
        required: [
            "deviceId",
            "sessionId",
            "generation",
            "applicationId",
            "sourceId",
            "kind",
            "groups",
            "tables",
            "truncated",
            "metadata",
        ]
    )

    private static let group = TrailMCPSchema.object(
        properties: [
            "name": TrailMCPSchema.string(),
            "entries": TrailMCPSchema.array(items: entry),
            "truncated": TrailMCPSchema.boolean(),
        ],
        required: ["name", "entries", "truncated"]
    )

    private static let entry = TrailMCPSchema.object(
        properties: [
            "key": TrailMCPSchema.string(),
            "value": TrailMCPSchema.string(),
            "type": TrailMCPSchema.string(),
            "truncated": TrailMCPSchema.boolean(),
        ],
        required: ["key", "value", "truncated"]
    )

    private static let table = TrailMCPSchema.object(
        properties: [
            "name": TrailMCPSchema.string(),
            "rowCount": TrailMCPSchema.integer(minimum: 0),
            "internal": TrailMCPSchema.boolean(),
        ],
        required: ["name", "rowCount", "internal"]
    )

    private static let tableResult = TrailMCPSchema.object(
        properties: [
            "deviceId": TrailMCPSchema.string(),
            "sessionId": TrailMCPSchema.string(),
            "generation": TrailMCPSchema.integer(minimum: 0),
            "applicationId": TrailMCPSchema.string(),
            "sourceId": TrailMCPSchema.string(),
            "table": TrailMCPSchema.string(),
            "columns": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "rows": TrailMCPSchema.array(
                items: TrailMCPSchema.array(items: TrailMCPSchema.string())
            ),
            "totalRows": TrailMCPSchema.integer(minimum: 0),
            "offset": TrailMCPSchema.integer(minimum: 0),
            "truncated": TrailMCPSchema.boolean(),
            "note": TrailMCPSchema.string(),
            "metadata": TrailMCPCommonSchemas.responseMetadata,
        ],
        required: [
            "deviceId",
            "sessionId",
            "generation",
            "applicationId",
            "sourceId",
            "table",
            "columns",
            "rows",
            "totalRows",
            "offset",
            "truncated",
            "metadata",
        ]
    )
}
