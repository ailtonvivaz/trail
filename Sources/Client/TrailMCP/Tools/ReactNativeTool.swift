import MCP
import TrailClient

/// React Native inspection for agents: whether Trail can read an app's JavaScript through its
/// Metro (and why not), and taking the app back after another debugger took it. Network traffic
/// picks the JavaScript source on its own when the status says `connected` (see `get_network_traffic`).
enum ReactNativeTool {
    private static let toolName = "connect_react_native"

    /// Published as separate tools so each one's annotations hold for every operation it accepts.
    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
            only: unsplitDefinitions(client: client, environmentDeviceID: environmentDeviceID),
            into: [
                .readOnly(
                    name: "get_react_native",
                    title: "Get React Native status",
                    description: "Whether the app is a React Native app in Debug whose JavaScript Trail can read through a reachable Metro (state `connected`), and why not otherwise (`noMetro`, `targetNotFound`, `ambiguousTarget`; `displaced` when another debugger, e.g. React Native DevTools, took an app that allows one debugger at a time). HTTP only. After `displaced`, connect_react_native lets Trail read the app again.",
                    operations: ["status"]
                ),
                .mutating(
                    name: "connect_react_native",
                    title: "Connect React Native",
                    description: "After get_react_native reports `displaced`, lets Trail read the app again: the next read takes the app back and React Native drops the other debugger (e.g. React Native DevTools), so only do it when the user asks.",
                    operations: ["connect"],
                    destructive: false,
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
                    name: toolName,
                    title: "React Native",
                    description: """
                    `status`: whether the app is a React Native app in Debug whose JavaScript Trail can \
                    read through a reachable Metro (state `connected`), and why not otherwise \
                    (`noMetro`, `targetNotFound`, `ambiguousTarget`; `displaced` when another debugger, \
                    e.g. React Native DevTools, took an app that allows one debugger at a time). HTTP only. \
                    `connect`: after `displaced`, lets Trail read the app again; the next read takes the app \
                    back and React Native drops the other debugger, so only do it when the user asks.
                    """,
                    inputSchema: inputSchema,
                    annotations: nil,
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        Arguments.self,
                        from: arguments,
                        allowedKeys: ["operation", "deviceId", "applicationId"]
                    )
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )
                    switch decoded.operation {
                    case .connect:
                        let status = try await client.reconnectReactNative(
                            deviceID: deviceID,
                            applicationID: decoded.applicationID
                        )
                        return try TrailMCPResult.success(text: "React Native status: \(status.state.rawValue).", output: status)
                    case .status:
                        let status = try await client.reactNativeStatus(
                            deviceID: deviceID,
                            applicationID: decoded.applicationID
                        )
                        return try TrailMCPResult.success(text: "React Native status: \(status.state.rawValue).", output: status)
                    }
                }
            )
        ]
    }

    private enum Operation: String, Decodable, Sendable, CaseIterable {
        case status
        case connect
    }

    private struct Arguments: Decodable, Sendable {
        let operation: Operation
        let deviceID: String?
        let applicationID: String
        private enum CodingKeys: String, CodingKey {
            case operation
            case deviceID = "deviceId"
            case applicationID = "applicationId"
        }
    }

    private static var inputSchema: Value {
        TrailMCPSchema.rootObject(
            properties: TrailMCPToolSupport.inputProperties([
                "operation": TrailMCPSchema.string(enum: Operation.allCases.map(\.rawValue)),
                "applicationId": TrailMCPSchema.string(),
            ]),
            required: ["operation", "applicationId"]
        )
    }

    private static var outputSchema: Value {
        TrailMCPSchema.rootObject(
            properties: [
                "deviceId": TrailMCPSchema.string(),
                "applicationId": TrailMCPSchema.string(),
                "state": TrailMCPSchema.string(enum: ReactNativeInspectionState.allCases.map(\.rawValue)),
                "metro": TrailMCPSchema.string(),
                "target": TrailMCPSchema.object(
                    properties: [
                        "id": TrailMCPSchema.string(),
                        "deviceName": TrailMCPSchema.string(),
                        "capabilities": TrailMCPSchema.object(
                            properties: [
                                "supportsMultipleDebuggers": TrailMCPSchema.boolean(),
                                "nativePageReloads": TrailMCPSchema.boolean(),
                            ],
                            required: ["supportsMultipleDebuggers", "nativePageReloads"]
                        ),
                        "reactNativeVersion": TrailMCPSchema.string(),
                    ],
                    required: ["id", "capabilities"]
                ),
                "metadata": TrailMCPCommonSchemas.responseMetadata,
            ],
            required: ["deviceId", "applicationId", "state", "metadata"]
        )
    }
}
