import MCP
import TrailClient

enum RotationLockTool {
    private static let toolName = "set_rotation_lock"

    /// Published as separate tools so each one's annotations hold for every operation it accepts.
    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
            only: unsplitDefinitions(client: client, environmentDeviceID: environmentDeviceID),
            into: [
                .readOnly(
                    name: "get_rotation_lock",
                    title: "Read rotation lock",
                    description: "Reads a physical Android device's own auto-rotate setting: automatic (the sensor decides), changedByTrail (Trail locked it and gives the user's own setting back when the Session ends) and lockedTurns (0...3 quarter turns it is held at, absent while automatic). Change it with set_rotation_lock. Simulators, emulators and iPhones have none: capability_unavailable.",
                    operations: ["status"]
                ),
                .mutating(
                    name: "set_rotation_lock",
                    title: "Rotation Lock",
                    description: "Turns a physical Android device's auto-rotate on (automatic true: the sensor decides again, and the restoration Trail owed the user is settled) or off (automatic false: holds the interface at the rotation it has now, after Trail saves the user's own setting; a device already locked is left as it is). rotate_device locks the rotation too, because the device would turn the interface back to its sensor within a moment. A rotation change is a geometry change: snapshots and refs taken before it are stale. Simulators, emulators and iPhones have none: capability_unavailable.",
                    operations: ["set"],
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
                    title: "Rotation Lock",
                    description: "Reads or changes a physical Android device's own auto-rotate setting. status reports automatic, changedByTrail (who locked it) and lockedTurns. set takes automatic: true gives the rotation back to the sensor and settles the restoration Trail owed the user; false holds the interface at its current rotation after Trail saves the user's own setting, restored when the Session ends. Simulators, emulators and iPhones have none: capability_unavailable.",
                    inputSchema: inputSchema,
                    annotations: nil,
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let decoded = try decode(arguments)
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )
                    switch decoded.operation {
                    case .status:
                        let result = try await client.deviceRotationLock(deviceID: deviceID)
                        return try TrailMCPResult.success(text: summary(result.state), output: Output(result))
                    case .set:
                        guard let automatic = decoded.automatic else {
                            throw TrailMCPArgumentError(message: "Rotation lock set needs automatic.")
                        }
                        let result = try await client.setDeviceRotationLock(deviceID: deviceID, automatic: automatic)
                        return try TrailMCPResult.success(text: summary(result.state), output: Output(result))
                    }
                }
            )
        ]
    }
}

extension RotationLockTool {
    fileprivate static func summary(_ state: DeviceRotationLockState) -> String {
        guard !state.automatic else { return "Auto-rotate is on." }
        let who = state.changedByTrail ? "locked by Trail (restored when the Session ends)" : "locked on the device"
        return "Auto-rotate is off, held at \(state.lockedTurns ?? 0) quarter turns, \(who)."
    }

    fileprivate enum Operation: String, Decodable, Sendable {
        case status
        case set
    }

    fileprivate struct Arguments: Decodable, Sendable {
        let operation: Operation
        let deviceID: String?
        let automatic: Bool?

        private enum CodingKeys: String, CodingKey {
            case operation, automatic
            case deviceID = "deviceId"
        }
    }

    fileprivate struct Output: Codable, Sendable {
        let deviceId: String
        let sessionId: String
        let generation: UInt64
        let state: DeviceRotationLockState
        let metadata: ResponseMetadata

        init(_ result: DeviceRotationLockResult) {
            deviceId = result.deviceID
            sessionId = result.sessionID
            generation = result.generation
            state = result.state
            metadata = result.metadata
        }
    }

    fileprivate static func decode(_ arguments: [String: Value]) throws -> Arguments {
        try TrailMCPArgumentDecoder.decode(
            Arguments.self,
            from: arguments,
            allowedKeys: ["operation", "deviceId", "automatic"],
            validate: validateArguments
        )
    }

    fileprivate static func validateArguments(_ arguments: [String: Value]) throws {
        guard case .string(let rawValue) = arguments["operation"],
            let operation = Operation(rawValue: rawValue)
        else {
            throw TrailMCPArgumentError(message: "Rotation lock operation is invalid.")
        }
        let allowedKeys: Set<String> =
            switch operation {
            case .status: ["operation", "deviceId"]
            case .set: ["operation", "deviceId", "automatic"]
            }
        try TrailMCPArgumentDecoder.rejectUnknownKeys(in: arguments, allowedKeys: allowedKeys)
    }
}

extension RotationLockTool {
    fileprivate static var inputSchema: Value {
        TrailMCPSchema.rootOneOf([
            TrailMCPSchema.object(
                properties: TrailMCPToolSupport.inputProperties([
                    "operation": TrailMCPSchema.constantString(Operation.status.rawValue)
                ]),
                required: ["operation"]
            ),
            TrailMCPSchema.object(
                properties: TrailMCPToolSupport.inputProperties([
                    "operation": TrailMCPSchema.constantString(Operation.set.rawValue),
                    "automatic": TrailMCPSchema.boolean(
                        description: "true: the sensor decides the rotation. false: hold the interface at its current rotation."
                    ),
                ]),
                required: ["operation", "automatic"]
            ),
        ])
    }

    fileprivate static var outputSchema: Value {
        TrailMCPSchema.rootObject(
            properties: [
                "deviceId": TrailMCPSchema.string(),
                "sessionId": TrailMCPSchema.string(),
                "generation": TrailMCPSchema.integer(minimum: 1),
                "state": TrailMCPSchema.object(
                    properties: [
                        "automatic": TrailMCPSchema.boolean(),
                        "changedByTrail": TrailMCPSchema.boolean(),
                        "lockedTurns": TrailMCPSchema.integer(minimum: 0, maximum: 3),
                    ],
                    required: ["automatic", "changedByTrail"]
                ),
                "metadata": TrailMCPCommonSchemas.responseMetadata,
            ],
            required: ["deviceId", "sessionId", "generation", "state", "metadata"]
        )
    }
}
