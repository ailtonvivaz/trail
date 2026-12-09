import MCP
import TrailClient

enum NetworkTrafficTool {
    private static let toolName = "set_network_traffic"

    /// Published as separate tools so each one's annotations hold for every operation it accepts.
    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
            only: unsplitDefinitions(client: client, environmentDeviceID: environmentDeviceID),
            into: [
                .readOnly(
                    name: "get_network_traffic",
                    title: "Get Network Traffic",
                    description: "Reads the state of daemon-owned Trail network traffic. The source is always reported in `source`: `javascript` for a React Native app in Debug with a reachable Metro (read from its JavaScript, no proxy; `inspector` says which Metro), `proxy` for any other app. Start or stop it with set_network_traffic.",
                    operations: ["state"]
                ),
                .mutating(
                    name: "set_network_traffic",
                    title: "Set Network Traffic",
                    description: "Starts or stops daemon-owned Trail network traffic. The source is automatic and always reported in `source`: `javascript` for a React Native app in Debug with a reachable Metro (read from its JavaScript, no proxy; `inspector` says which Metro), `proxy` for any other app. A proxy start may answer `reattach-required`: pass `relaunch: true` to relaunch the app and return once it intercepts. Network conditions exist only with the proxy.",
                    operations: ["start", "stop"],
                    destructive: false,
                    idempotent: false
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
                    title: "Manage Network Traffic",
                    description: """
                    Starts, inspects, or stops daemon-owned Trail network traffic. The source is \
                    automatic and always reported in `source`: `javascript` for a React Native app in \
                    Debug with a reachable Metro (read from its JavaScript, no proxy; `inspector` says \
                    which Metro), `proxy` for any other app. Network conditions exist only with the proxy.
                    """,
                    inputSchema: inputSchema,
                    annotations: nil,
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        Arguments.self,
                        from: arguments,
                        allowedKeys: ["operation", "deviceId", "applicationId", "trafficId", "relaunch"],
                        validate: validateArguments
                    )
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )

                    let state: NetworkTrafficState
                    let text: String
                    switch decoded.operation {
                    case .start:
                        state = try await client.startNetworkTraffic(
                            deviceID: deviceID,
                            applicationID: try required(
                                decoded.applicationID,
                                field: "applicationId"
                            ),
                            trafficID: decoded.trafficID,
                            relaunch: decoded.relaunch ?? false
                        )
                        text = state.lifecycle == .reattachRequired
                            ? "Network traffic started; relaunch the app (relaunch: true) for its traffic to appear."
                            : "Network traffic started."
                    case .state:
                        state = try await client.networkTrafficState(deviceID: deviceID)
                        text = "Network traffic state read."
                    case .stop:
                        state = try await client.stopNetworkTraffic(deviceID: deviceID)
                        text = "Network traffic stopped."
                    }
                    return try TrailMCPResult.success(text: text, output: state)
                }
            )
        ]
    }
}

extension NetworkTrafficTool {
    fileprivate enum Operation: String, Decodable, Sendable {
        case start
        case state
        case stop
    }

    fileprivate struct Arguments: Decodable, Sendable {
        let operation: Operation
        let deviceID: String?
        let applicationID: String?
        let trafficID: String?
        let relaunch: Bool?

        private enum CodingKeys: String, CodingKey {
            case operation
            case deviceID = "deviceId"
            case applicationID = "applicationId"
            case trafficID = "trafficId"
            case relaunch
        }
    }

    fileprivate static func validateArguments(_ arguments: [String: Value]) throws {
        let operation = try operation(in: arguments)
        let allowedKeys: Set<String> =
            switch operation {
            case .start: ["operation", "deviceId", "applicationId", "trafficId", "relaunch"]
            case .state, .stop: ["operation", "deviceId"]
            }
        try TrailMCPArgumentDecoder.rejectUnknownKeys(
            in: arguments,
            allowedKeys: allowedKeys
        )
    }

    fileprivate static func operation(in arguments: [String: Value]) throws -> Operation {
        guard case .string(let rawValue)? = arguments["operation"],
            let operation = Operation(rawValue: rawValue)
        else {
            throw TrailMCPArgumentError(message: "Network traffic operation is invalid.")
        }
        return operation
    }

    fileprivate static func required<Value>(_ value: Value?, field: String) throws -> Value {
        guard let value else {
            throw TrailMCPArgumentError(message: "Missing required argument: \(field).")
        }
        return value
    }
}

extension NetworkTrafficTool {
    fileprivate static var inputSchema: Value {
        TrailMCPSchema.rootOneOf([
            TrailMCPSchema.object(
                properties: TrailMCPToolSupport.inputProperties([
                    "operation": TrailMCPSchema.constantString(Operation.start.rawValue),
                    "applicationId": TrailMCPSchema.string(),
                    "trafficId": TrailMCPSchema.string(),
                    "relaunch": TrailMCPSchema.boolean(
                        description: "Relaunch the app when the traffic needs it to attach, then wait until it intercepts."
                    ),
                ]),
                required: ["operation", "applicationId"]
            ),
            TrailMCPSchema.object(
                properties: TrailMCPToolSupport.inputProperties([
                    "operation": TrailMCPSchema.constantString(Operation.state.rawValue)
                ]),
                required: ["operation"]
            ),
            TrailMCPSchema.object(
                properties: TrailMCPToolSupport.inputProperties([
                    "operation": TrailMCPSchema.constantString(Operation.stop.rawValue)
                ]),
                required: ["operation"]
            ),
        ])
    }

    fileprivate static var outputSchema: Value {
        TrailMCPSchema.rootObject(
            properties: [
                "deviceId": TrailMCPSchema.string(),
                "lifecycle": TrailMCPSchema.string(
                    enum: NetworkTrafficLifecycle.allCases.map(\.rawValue)
                ),
                "trafficId": TrailMCPSchema.string(),
                "applicationId": TrailMCPSchema.string(),
                "sessionId": TrailMCPSchema.string(),
                "generation": TrailMCPSchema.integer(minimum: 0),
                "proxy": TrailMCPSchema.string(),
                "mechanism": TrailMCPSchema.string(),
                "caInstalled": TrailMCPSchema.boolean(),
                "requiresRelaunch": TrailMCPSchema.boolean(),
                "verified": TrailMCPSchema.boolean(),
                "openConnectionCount": TrailMCPSchema.integer(minimum: 0),
                "reason": TrailMCPSchema.string(),
                "source": TrailMCPSchema.string(enum: NetworkTrafficSource.allCases.map(\.rawValue)),
                "inspector": TrailMCPSchema.object(
                    properties: [
                        "endpoint": TrailMCPSchema.string(),
                        "targetId": TrailMCPSchema.string(),
                        "reactNativeVersion": TrailMCPSchema.string(),
                    ],
                    required: ["endpoint", "targetId"]
                ),
                "metadata": TrailMCPCommonSchemas.responseMetadata,
            ],
            required: ["deviceId", "lifecycle", "openConnectionCount", "metadata"]
        )
    }
}
