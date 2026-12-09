import MCP
import TrailClient

enum PermissionsTool {
    fileprivate enum Operation: String, Decodable, Sendable {
        case list
        case set
        case reset
    }

    private struct Arguments: Decodable, Sendable {
        let operation: Operation
        let deviceID: String?
        let applicationID: String?
        let legacyBundleID: String?
        let kind: PermissionKind?
        let status: PermissionStatus?

        /// The app: `applicationId`, as every other Trail tool names it, or `bundleId`, the
        /// name this tool used first.
        var bundleID: String {
            get throws {
                switch (applicationID, legacyBundleID) {
                case let (id?, nil), let (nil, id?): return id
                case let (id?, other?) where id == other: return id
                case (nil, nil):
                    throw TrailMCPArgumentError(message: "Missing required argument: applicationId.")
                default:
                    throw TrailMCPArgumentError(message: "Give applicationId or bundleId, not two different apps.")
                }
            }
        }

        private enum CodingKeys: String, CodingKey {
            case operation
            case deviceID = "deviceId"
            case applicationID = "applicationId"
            case legacyBundleID = "bundleId"
            case kind
            case status
        }
    }

    /// Published as separate tools so each one's annotations hold for every operation it accepts.
    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
            only: unsplitDefinitions(client: client, environmentDeviceID: environmentDeviceID),
            into: [
                .readOnly(
                    name: "list_permissions",
                    title: "List app permissions",
                    description: "Lists application permissions on a device. Change them with set_permission or reset_permissions.",
                    operations: ["list"]
                ),
                .mutating(
                    name: "set_permission",
                    title: "Set app permission",
                    description: "Grants or revokes application permissions on a device.",
                    operations: ["set"],
                    destructive: false,
                    idempotent: true
                ),
                .mutating(
                    name: "reset_permissions",
                    title: "Reset app permissions",
                    description: "Resets all permissions of an application on a device.",
                    operations: ["reset"],
                    destructive: true,
                    idempotent: true
                ),
            ]
        )
    }

    static func unsplitDefinitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "trail_permissions",
                    title: "Manage app permissions",
                    description:
                        "Lists, sets, or resets application permissions on a Trail device.",
                    inputSchema: PermissionsSchemas.input,
                    annotations: nil,
                    outputSchema: PermissionsSchemas.output
                ),
                handler: { arguments in
                    let decoded = try decode(arguments)
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )

                    switch decoded.operation {
                    case .list:
                        let output = try await client.listAppPermissions(
                            deviceID: deviceID,
                            bundleID: try decoded.bundleID
                        )
                        return try TrailMCPResult.success(
                            text: "Listed permissions for \(output.bundleID).",
                            output: output
                        )
                    case .set:
                        guard let kind = decoded.kind, let status = decoded.status else {
                            throw TrailMCPArgumentError(
                                message: "Permission set requires kind and status."
                            )
                        }
                        let output = try await client.setAppPermission(
                            deviceID: deviceID,
                            bundleID: try decoded.bundleID,
                            kind: kind,
                            status: status
                        )
                        return try TrailMCPResult.success(
                            text: "Set \(kind.rawValue) permission for \(output.bundleID).",
                            output: output
                        )
                    case .reset:
                        let output = try await client.resetAppPermissions(
                            deviceID: deviceID,
                            bundleID: try decoded.bundleID
                        )
                        return try TrailMCPResult.success(
                            text: "Reset permissions for \(output.bundleID).",
                            output: output
                        )
                    }
                }
            )
        ]
    }

    private static func decode(_ arguments: [String: Value]) throws -> Arguments {
        let operation = try operation(in: arguments)
        let allowedKeys: Set<String> =
            switch operation {
            case .list, .reset:
                ["operation", "deviceId", "applicationId", "bundleId"]
            case .set:
                ["operation", "deviceId", "applicationId", "bundleId", "kind", "status"]
            }

        return try TrailMCPArgumentDecoder.decode(
            Arguments.self,
            from: arguments,
            allowedKeys: allowedKeys
        )
    }

    private static func operation(in arguments: [String: Value]) throws -> Operation {
        guard case .string(let rawValue)? = arguments["operation"],
            let operation = Operation(rawValue: rawValue)
        else {
            throw TrailMCPArgumentError(
                message: "Permission operation must be list, set, or reset."
            )
        }
        return operation
    }
}

private enum PermissionsSchemas {
    static let input = TrailMCPSchema.rootOneOf([
        operationInput(.list),
        operationInput(
            .set,
            properties: [
                "kind": TrailMCPSchema.string(enum: PermissionKind.allCases.map(\.rawValue)),
                "status": TrailMCPSchema.string(
                    enum: PermissionStatus.allCases.map(\.rawValue)
                ),
            ],
            required: ["kind", "status"]
        ),
        operationInput(.reset),
    ])

    static let output = TrailMCPSchema.rootObject(
        // AppPermissionsResult uses synthesized CodingKeys, so ID suffixes stay uppercase.
        properties: [
            "deviceID": TrailMCPSchema.string(),
            "sessionID": TrailMCPSchema.string(),
            "generation": TrailMCPSchema.integer(minimum: 0),
            "bundleID": TrailMCPSchema.string(),
            "permissions": TrailMCPSchema.array(items: permission),
            "note": TrailMCPSchema.string(),
            "metadata": TrailMCPCommonSchemas.responseMetadata,
        ],
        required: [
            "deviceID",
            "sessionID",
            "generation",
            "bundleID",
            "permissions",
            "metadata",
        ]
    )

    private static let permission = TrailMCPSchema.object(
        properties: [
            "kind": TrailMCPSchema.string(enum: PermissionKind.allCases.map(\.rawValue)),
            "label": TrailMCPSchema.string(),
            "status": TrailMCPSchema.string(enum: PermissionStatus.allCases.map(\.rawValue)),
            "settableStatuses": TrailMCPSchema.array(
                items: TrailMCPSchema.string(enum: PermissionStatus.allCases.map(\.rawValue))
            ),
            "nativeIdentifiers": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "impacts": TrailMCPSchema.array(items: permissionImpact),
            "note": TrailMCPSchema.string(),
        ],
        required: [
            "kind",
            "label",
            "status",
            "settableStatuses",
            "nativeIdentifiers",
            "impacts",
        ]
    )

    private static let permissionImpact = TrailMCPSchema.object(
        properties: [
            "status": TrailMCPSchema.string(enum: PermissionStatus.allCases.map(\.rawValue)),
            "impact": TrailMCPSchema.string(enum: [
                PermissionChangeImpact.none.rawValue,
                PermissionChangeImpact.appRestart.rawValue,
                PermissionChangeImpact.springboardRestart.rawValue,
            ]),
        ],
        required: ["status", "impact"]
    )

    private static func operationInput(
        _ operation: PermissionsTool.Operation,
        properties: [String: Value] = [:],
        required: [String] = []
    ) -> Value {
        TrailMCPSchema.object(
            properties: TrailMCPToolSupport.inputProperties(
                [
                    "operation": TrailMCPSchema.constantString(operation.rawValue),
                    "applicationId": TrailMCPSchema.string(),
                    // The name this tool used first; same meaning as applicationId.
                    "bundleId": TrailMCPSchema.string(),
                ].merging(properties) { _, replacement in replacement }),
            required: ["operation"] + required
        )
    }
}
