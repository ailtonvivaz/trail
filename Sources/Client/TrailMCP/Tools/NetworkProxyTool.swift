import MCP
import TrailClient

enum NetworkProxyTool {
    private static let toolName = "set_network_proxy"

    /// Published as separate tools so each one's annotations hold for every operation it accepts.
    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
            only: unsplitDefinitions(client: client, environmentDeviceID: environmentDeviceID),
            into: [
                .readOnly(
                    name: "get_network_proxy",
                    title: "Get Network Proxy",
                    description: "Probes the Trail network proxy for one device and application: whether its traffic goes through the proxy. Configure or clear it with set_network_proxy.",
                    operations: ["probe"],
                    // probe
                    outputSchema: TrailMCPToolSplitter.outputBranches(outputSchema, [2])
                ),
                .mutating(
                    name: "set_network_proxy",
                    title: "Set Network Proxy",
                    description: "Configures or clears the Trail network proxy for one device. Check it with get_network_proxy.",
                    operations: ["configure", "clear"],
                    destructive: false,
                    idempotent: true,
                    // configuration, clear
                    outputSchema: TrailMCPToolSplitter.outputBranches(outputSchema, [0, 1])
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
                    title: "Manage Network Proxy",
                    description:
                        "Configures, clears, or probes the Trail network proxy for one device.",
                    inputSchema: inputSchema,
                    annotations: nil,
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        Arguments.self,
                        from: arguments,
                        allowedKeys: [
                            "operation", "deviceId", "configuration", "trafficId",
                            "applicationId",
                        ],
                        validate: validateArguments
                    )
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )

                    switch decoded.operation {
                    case .configure:
                        let configuration = try required(
                            decoded.configuration,
                            field: "configuration"
                        ).makeConfiguration()
                        let result = try await client.configureNetworkProxy(
                            deviceID: deviceID,
                            configuration: configuration
                        )
                        return try TrailMCPResult.success(
                            text: "Network proxy configured.",
                            output: result
                        )
                    case .clear:
                        let result = try await client.clearNetworkProxy(deviceID: deviceID)
                        return try TrailMCPResult.success(
                            text: "Network proxy cleared.",
                            output: result
                        )
                    case .probe:
                        let result = try await client.probeNetworkProxy(
                            deviceID: deviceID,
                            trafficID: try required(decoded.trafficID, field: "trafficId"),
                            applicationID: try required(
                                decoded.applicationID,
                                field: "applicationId"
                            )
                        )
                        return try TrailMCPResult.success(
                            text: "Network proxy probe completed.",
                            output: result
                        )
                    }
                }
            )
        ]
    }
}

extension NetworkProxyTool {
    fileprivate enum Operation: String, Decodable, Sendable {
        case configure
        case clear
        case probe
    }

    fileprivate struct Arguments: Decodable, Sendable {
        let operation: Operation
        let deviceID: String?
        let configuration: ConfigurationArguments?
        let trafficID: String?
        let applicationID: String?

        private enum CodingKeys: String, CodingKey {
            case operation, configuration
            case deviceID = "deviceId"
            case trafficID = "trafficId"
            case applicationID = "applicationId"
        }
    }

    fileprivate struct ConfigurationArguments: Decodable, Sendable {
        let host: String?
        let port: Int
        let caCertificatePath: String?
        let trafficID: String
        let applicationID: String

        private enum CodingKeys: String, CodingKey {
            case host, port, caCertificatePath
            case trafficID = "trafficId"
            case applicationID = "applicationId"
        }

        func makeConfiguration() throws -> NetworkProxyConfiguration {
            try NetworkProxyConfiguration(
                host: host ?? "127.0.0.1",
                port: port,
                caCertificatePath: caCertificatePath,
                trafficID: trafficID,
                applicationID: applicationID
            )
        }
    }

    fileprivate static func validateArguments(_ arguments: [String: Value]) throws {
        let operation = try operation(in: arguments)
        let allowedKeys: Set<String> =
            switch operation {
            case .configure: ["operation", "deviceId", "configuration"]
            case .clear: ["operation", "deviceId"]
            case .probe: ["operation", "deviceId", "trafficId", "applicationId"]
            }
        try TrailMCPArgumentDecoder.rejectUnknownKeys(
            in: arguments,
            allowedKeys: allowedKeys
        )

        if operation == .configure {
            _ = try TrailMCPArgumentDecoder.object(
                arguments["configuration"],
                field: "configuration",
                allowedKeys: [
                    "host", "port", "caCertificatePath", "trafficId", "applicationId",
                ]
            )
        }
    }

    fileprivate static func operation(in arguments: [String: Value]) throws -> Operation {
        guard case .string(let rawValue)? = arguments["operation"],
            let operation = Operation(rawValue: rawValue)
        else {
            throw TrailMCPArgumentError(message: "Network proxy operation is invalid.")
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

extension NetworkProxyTool {
    fileprivate static var inputSchema: Value {
        TrailMCPSchema.rootOneOf([
            TrailMCPSchema.object(
                properties: TrailMCPToolSupport.inputProperties([
                    "operation": TrailMCPSchema.constantString(Operation.configure.rawValue),
                    "configuration": configurationSchema,
                ]),
                required: ["operation", "configuration"]
            ),
            TrailMCPSchema.object(
                properties: TrailMCPToolSupport.inputProperties([
                    "operation": TrailMCPSchema.constantString(Operation.clear.rawValue)
                ]),
                required: ["operation"]
            ),
            TrailMCPSchema.object(
                properties: TrailMCPToolSupport.inputProperties([
                    "operation": TrailMCPSchema.constantString(Operation.probe.rawValue),
                    "trafficId": TrailMCPSchema.string(),
                    "applicationId": TrailMCPSchema.string(),
                ]),
                required: ["operation", "trafficId", "applicationId"]
            ),
        ])
    }

    fileprivate static var configurationSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "host": TrailMCPSchema.string(
                    description: "Proxy host. Defaults to 127.0.0.1 when omitted."
                ),
                "port": TrailMCPSchema.integer(),
                "caCertificatePath": TrailMCPSchema.string(
                    description: "Domain path passed to the Trail daemon without being read by MCP."
                ),
                "trafficId": TrailMCPSchema.string(),
                "applicationId": TrailMCPSchema.string(),
            ],
            required: ["port", "trafficId", "applicationId"]
        )
    }

    fileprivate static var outputSchema: Value {
        TrailMCPSchema.rootAnyOf([
            configurationResultSchema,
            clearResultSchema,
            probeResultSchema,
        ])
    }

    fileprivate static var configurationResultSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "deviceId": TrailMCPSchema.string(),
                "sessionId": TrailMCPSchema.string(),
                "generation": TrailMCPSchema.integer(minimum: 0),
                "proxy": TrailMCPSchema.string(),
                "mechanism": TrailMCPSchema.string(),
                "caInstalled": TrailMCPSchema.boolean(),
                "requiresRelaunch": TrailMCPSchema.boolean(),
                "metadata": TrailMCPCommonSchemas.responseMetadata,
            ],
            required: [
                "deviceId", "sessionId", "generation", "proxy", "mechanism",
                "caInstalled", "requiresRelaunch", "metadata",
            ]
        )
    }

    fileprivate static var clearResultSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "deviceId": TrailMCPSchema.string(),
                "sessionId": TrailMCPSchema.string(),
                "generation": TrailMCPSchema.integer(minimum: 0),
                "cleared": TrailMCPSchema.boolean(),
                "metadata": TrailMCPCommonSchemas.responseMetadata,
            ],
            required: ["deviceId", "sessionId", "generation", "cleared", "metadata"]
        )
    }

    fileprivate static var probeResultSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "deviceId": TrailMCPSchema.string(),
                "sessionId": TrailMCPSchema.string(),
                "generation": TrailMCPSchema.integer(minimum: 0),
                "verified": TrailMCPSchema.boolean(),
                "trafficId": TrailMCPSchema.string(),
                "processId": TrailMCPSchema.integer(),
                "reason": TrailMCPSchema.string(),
                "metadata": TrailMCPCommonSchemas.responseMetadata,
            ],
            required: ["deviceId", "sessionId", "generation", "verified", "metadata"]
        )
    }
}
