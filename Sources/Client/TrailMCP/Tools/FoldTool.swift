import MCP
import TrailClient

enum FoldTool {
    private static let toolName = "set_fold"

    /// Published as separate tools so each one's annotations hold for every operation it accepts.
    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
            only: unsplitDefinitions(client: client, environmentDeviceID: environmentDeviceID),
            into: [
                .readOnly(
                    name: "get_fold",
                    title: "Read device fold",
                    description: "Reads the hinge of a foldable device (iPhone Duo, Pixel Fold): the lit panel's posture, the hinge angle, the physical orientation, the named pose and supportedPoses (the poses this device can hold; a Pixel Fold has no tent). Move it with set_fold. Single-panel devices fail capability_unavailable.",
                    operations: ["status"]
                ),
                .mutating(
                    name: "set_fold",
                    title: "Device Fold",
                    description: "Moves the hinge of a foldable device (iPhone Duo, Pixel Fold). set takes exactly one of: a posture (folded 0°, unfolded 180°), a pose, or an angle (the device picks the panel). A pose is the shape of the fold, apart from how the device is held: closed 0° cover, tent 50° cover, laptop 110° inner, book 130° inner, open 180° inner; a pose the device cannot hold (get_fold supportedPoses) fails capability_unavailable reason=pose_unreachable. tent and laptop are put down landscapeLeft; every other target leaves the device held as it is. orientation holds it that way instead (open held landscapeLeft shows the iPhone Duo's inner panel tall). A posture or pose waits for its panel to light and fails timeout otherwise. A posture change is a geometry change: snapshots and refs taken before it are stale. Single-panel devices fail capability_unavailable.",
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
                    title: "Device Fold",
                    description: "Reads or moves the hinge of a foldable device (iPhone Duo, Pixel Fold). status reports the lit panel's posture, the hinge angle, the physical orientation, the named pose and supportedPoses (the poses this device can hold; a Pixel Fold has no tent, and any other pose fails capability_unavailable reason=pose_unreachable). set takes exactly one of: a posture (folded 0°, unfolded 180°), a pose, or an angle (the device picks the panel). A pose is the shape of the fold, apart from how the device is held: closed 0° cover, tent 50° cover, laptop 110° inner, book 130° inner, open 180° inner. tent and laptop are put down landscapeLeft; every other target leaves the device held as it is. orientation holds it that way instead (open held landscapeLeft shows the iPhone Duo's inner panel tall). A posture or pose waits for its panel to light and fails timeout otherwise. A posture change is a geometry change: snapshots and refs taken before it are stale. Single-panel devices fail capability_unavailable.",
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
                        let result = try await client.deviceFold(deviceID: deviceID)
                        return try TrailMCPResult.success(
                            text: summary(result.state),
                            output: FoldOutput(status: result)
                        )
                    case .set:
                        let target: DeviceFoldTarget
                        switch (decoded.posture, decoded.pose, decoded.angleDegrees) {
                        case let (posture?, nil, nil): target = .posture(posture)
                        case let (nil, pose?, nil): target = .pose(pose)
                        case let (nil, nil, angle?): target = .angle(angle)
                        default:
                            throw TrailMCPArgumentError(
                                message: "Fold set takes exactly one of posture, pose or angleDegrees."
                            )
                        }
                        let result = try await client.changeDeviceFold(
                            deviceID: deviceID,
                            target: target,
                            orientation: decoded.orientation,
                            sweepMilliseconds: decoded.sweepMilliseconds
                        )
                        return try TrailMCPResult.success(
                            text: summary(result.after),
                            output: FoldOutput(change: result)
                        )
                    }
                }
            )
        ]
    }
}

extension FoldTool {
    fileprivate static func summary(_ state: DeviceFoldState) -> String {
        let pose = state.pose.map { ", pose \($0.rawValue)" } ?? ""
        let poses = state.supportedPoses.map(\.rawValue).joined(separator: ", ")
        return "Posture \(state.posture.rawValue)\(pose). Poses: \(poses)."
    }

    fileprivate enum Operation: String, Decodable, Sendable {
        case status
        case set
    }

    fileprivate struct Arguments: Decodable, Sendable {
        let operation: Operation
        let deviceID: String?
        let posture: DevicePosture?
        let pose: DevicePose?
        let angleDegrees: Double?
        let orientation: DevicePhysicalOrientation?
        let sweepMilliseconds: Int?

        private enum CodingKeys: String, CodingKey {
            case operation, posture, pose, angleDegrees, orientation, sweepMilliseconds
            case deviceID = "deviceId"
        }
    }

    /// One output shape for both operations; `before` and `durationMilliseconds` only follow a set.
    fileprivate struct FoldOutput: Codable, Sendable {
        let deviceId: String
        let sessionId: String
        let generation: UInt64
        let state: DeviceFoldState
        let before: DeviceFoldState?
        let durationMilliseconds: Int?
        let metadata: ResponseMetadata

        init(status: DeviceFoldResult) {
            deviceId = status.deviceID
            sessionId = status.sessionID
            generation = status.generation
            state = status.state
            before = nil
            durationMilliseconds = nil
            metadata = status.metadata
        }

        init(change: DeviceFoldChangeResult) {
            deviceId = change.deviceID
            sessionId = change.sessionID
            generation = change.generation
            state = change.after
            before = change.before
            durationMilliseconds = change.durationMilliseconds
            metadata = change.metadata
        }
    }

    fileprivate static func decode(_ arguments: [String: Value]) throws -> Arguments {
        try TrailMCPArgumentDecoder.decode(
            Arguments.self,
            from: arguments,
            allowedKeys: [
                "operation", "deviceId", "posture", "pose", "angleDegrees", "orientation",
                "sweepMilliseconds",
            ],
            validate: validateArguments
        )
    }

    fileprivate static func validateArguments(_ arguments: [String: Value]) throws {
        guard case .string(let rawValue) = arguments["operation"],
            let operation = Operation(rawValue: rawValue)
        else {
            throw TrailMCPArgumentError(message: "Fold operation is invalid.")
        }
        let allowedKeys: Set<String> =
            switch operation {
            case .status: ["operation", "deviceId"]
            case .set:
                [
                    "operation", "deviceId", "posture", "pose", "angleDegrees", "orientation",
                    "sweepMilliseconds",
                ]
            }
        try TrailMCPArgumentDecoder.rejectUnknownKeys(in: arguments, allowedKeys: allowedKeys)
    }
}

extension FoldTool {
    private static let postureSchema = TrailMCPSchema.string(
        enum: DevicePosture.allCases.map(\.rawValue)
    )
    private static let poseSchema = TrailMCPSchema.string(
        enum: DevicePose.allCases.map(\.rawValue)
    )
    private static let orientationSchema = TrailMCPSchema.string(
        enum: DevicePhysicalOrientation.allCases.map(\.rawValue)
    )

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
                    "posture": postureSchema,
                    "orientation": holdOrientationSchema,
                    "sweepMilliseconds": TrailMCPSchema.integer(minimum: 0, maximum: 5_000),
                ]),
                required: ["operation", "posture"]
            ),
            TrailMCPSchema.object(
                properties: TrailMCPToolSupport.inputProperties([
                    "operation": TrailMCPSchema.constantString(Operation.set.rawValue),
                    "pose": poseSchema,
                    "orientation": holdOrientationSchema,
                    "sweepMilliseconds": TrailMCPSchema.integer(minimum: 0, maximum: 5_000),
                ]),
                required: ["operation", "pose"]
            ),
            TrailMCPSchema.object(
                properties: TrailMCPToolSupport.inputProperties([
                    "operation": TrailMCPSchema.constantString(Operation.set.rawValue),
                    "angleDegrees": TrailMCPSchema.number(minimum: 0, maximum: 180),
                    "orientation": holdOrientationSchema,
                    "sweepMilliseconds": TrailMCPSchema.integer(minimum: 0, maximum: 5_000),
                ]),
                required: ["operation", "angleDegrees"]
            ),
        ])
    }

    /// The orientations a fold change can hold the device in.
    private static var holdOrientationSchema: Value {
        TrailMCPSchema.string(enum: ["portrait", "portraitUpsideDown", "landscapeLeft", "landscapeRight"])
    }

    private static var stateSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "posture": postureSchema,
                "hingeAngleDegrees": TrailMCPSchema.number(),
                "displayIdentifier": TrailMCPSchema.integer(minimum: 0),
                "panelCount": TrailMCPSchema.integer(minimum: 2),
                "orientation": orientationSchema,
                "pose": poseSchema,
                "supportedPoses": TrailMCPSchema.array(items: poseSchema),
            ],
            required: ["posture", "displayIdentifier", "panelCount", "supportedPoses"]
        )
    }

    fileprivate static var outputSchema: Value {
        TrailMCPSchema.rootObject(
            properties: [
                "deviceId": TrailMCPSchema.string(),
                "sessionId": TrailMCPSchema.string(),
                "generation": TrailMCPSchema.integer(minimum: 1),
                "state": stateSchema,
                "before": stateSchema,
                "durationMilliseconds": TrailMCPSchema.integer(minimum: 0),
                "metadata": TrailMCPCommonSchemas.responseMetadata,
            ],
            required: ["deviceId", "sessionId", "generation", "state", "metadata"]
        )
    }
}
