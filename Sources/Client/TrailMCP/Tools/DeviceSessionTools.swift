import MCP
import TrailClient

enum DeviceSessionTools {
    private struct EmptyArguments: Decodable, Sendable {}

    private struct SessionProbeArguments: Decodable, Sendable {
        let deviceID: String?

        private enum CodingKeys: String, CodingKey {
            case deviceID = "deviceId"
        }
    }

    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
                devicesDefinition(client: client),
                into: [
                    .readOnly(
                        name: "list_devices",
                        title: "List devices",
                        description:
                            "Lists the devices Trail discovers. displayState is the state to show (starting, stopping, off, disconnected, inUseByOtherTrail, needsAttention, connected, on, opening, inUse, reconnecting, failed); A known physical device stays listed, with presence and lastSeenMilliseconds, until forget_device; use_device keeps one open. Start a simulator or emulator with start_device; stop or restart it with stop_device.",
                        operations: ["list"],
                        outputSchema: DeviceSessionSchemas.deviceListOutput
                    ),
                    .mutating(
                        name: "start_device",
                        title: "Start a device",
                        description:
                            "Starts (boots) a simulator or emulator in any state; a device already started is left as it is. A device with a screen lock comes back locked.",
                        operations: ["start"],
                        destructive: false,
                        idempotent: true,
                        outputSchema: DeviceSessionSchemas.lifecycleOutput
                    ),
                    .mutating(
                        name: "stop_device",
                        title: "Stop or restart a device",
                        description:
                            "Stops (shuts down) or restarts (reboots, with operation restart) a simulator or emulator. Each accepts a device in any state; restarting a stopped device only starts it. A device with a screen lock comes back locked after a restart.",
                        operations: ["stop", "restart"],
                        // stop and restart end the device's Session for every client.
                        destructive: true,
                        // restart reboots again on every call.
                        idempotent: false,
                        outputSchema: DeviceSessionSchemas.lifecycleOutput
                    ),
                    .readOnly(
                        name: "get_device_model",
                        title: "Get the device 3D model",
                        description:
                            "Describes the 3D model the daemon serves for a running foldable (kind, format, sha256, byteCount, sourceRevision, variants) without its bytes; `trail devices model <device> --out <file>` downloads it. A device without a hinge fails capability_unavailable (reason device_not_foldable); a foldable whose model the Mac lacks fails capability_unavailable (reason model_unavailable).",
                        operations: ["model"],
                        outputSchema: DeviceSessionSchemas.deviceModelOutput
                    ),
                ]
            )
            + [
                sessionsDefinition(client: client),
                sessionProbeDefinition(
                    client: client,
                    environmentDeviceID: environmentDeviceID
                ),
            ]
    }

    private enum DevicesOperation: String, Decodable, Sendable {
        case list
        case start
        case stop
        case restart
        case model
    }

    private struct DevicesArguments: Decodable, Sendable {
        let operation: DevicesOperation?
        let deviceID: String?
        let coldBoot: Bool?

        private enum CodingKeys: String, CodingKey {
            case operation
            case deviceID = "deviceId"
            case coldBoot
        }
    }

    private static func devicesDefinition(
        client: any TrailMCPClient
    ) -> TrailMCPToolDefinition {
        TrailMCPToolDefinition(
            tool: Tool(
                name: "list_devices",
                title: "Manage Trail devices",
                description:
                    "Lists the devices Trail discovers (the default operation), or starts (boots), stops (shuts down) or restarts (reboots) a simulator or emulator. start, stop and restart accept a device in any state; restarting a stopped device only starts it. A device with a screen lock comes back locked after a restart. model describes the 3D model the daemon serves for a running foldable (kind, format, sha256, byteCount, sourceRevision, variants) without its bytes; `trail devices model <device> --out <file>` downloads it. A device without a hinge fails capability_unavailable (reason device_not_foldable), a foldable whose model the Mac lacks fails capability_unavailable (reason model_unavailable).",
                inputSchema: DeviceSessionSchemas.devicesInput,
                // Published through the split in definitions(client:environmentDeviceID:).
                annotations: nil,
                outputSchema: DeviceSessionSchemas.devicesOutput
            ),
            handler: { arguments in
                let decoded = try decodeDevicesArguments(arguments)
                switch decoded.operation ?? .list {
                case .list:
                    let output = try await client.devices()
                    let noun = pluralized("device", count: output.devices.count)
                    let text = "Found \(output.devices.count) Trail \(noun)."
                    // The list carries no lock state, so the brief leaves `lock` out; it is a Session
                    // reading (probe_session deviceLock), and probing every device here would
                    // acquire a Session per device.
                    return try TrailMCPResult.success(text: text, output: DeviceListBrief(output))
                case .start:
                    let output = try await client.startDevice(
                        deviceID: try requiredDevice(decoded, operation: "start"),
                        coldBoot: decoded.coldBoot ?? false
                    )
                    let state = output.alreadyStarted ? "was already started" : "started"
                    let text = "\(output.device.name) (\(output.device.reference)) \(state)."
                    return try TrailMCPResult.success(text: text, output: DevicePowerBrief(output))
                case .stop:
                    let output = try await client.stopDevice(
                        deviceID: try requiredDevice(decoded, operation: "stop")
                    )
                    let state = output.alreadyStopped ? "was already stopped" : "stopped"
                    let text = "\(output.device.name) (\(output.device.reference)) \(state)."
                    return try TrailMCPResult.success(text: text, output: DevicePowerBrief(output))
                case .restart:
                    let output = try await client.restartDevice(
                        deviceID: try requiredDevice(decoded, operation: "restart")
                    )
                    let state = output.wasStopped ? "was stopped and is now started" : "restarted"
                    let text = "\(output.device.name) (\(output.device.reference)) \(state)."
                    return try TrailMCPResult.success(text: text, output: DevicePowerBrief(output))
                case .model:
                    let model = try await client.resolveDeviceModel(
                        deviceID: try requiredDevice(decoded, operation: "model")
                    )
                    return try TrailMCPResult.success(
                        text: "\(model.kind.rawValue) \(model.format.rawValue) model, \(model.byteCount) bytes, sha256 \(model.sha256).",
                        output: DeviceModelOutput(model)
                    )
                }
            }
        )
    }

    /// The descriptor as MCP shows it; the model bytes never travel over MCP.
    private struct DeviceModelOutput: Codable, Sendable {
        let deviceId: String
        let kind: String
        let format: String
        let sha256: String
        let byteCount: Int
        let sourceRevision: String
        let variants: [String]
        let metadata: ResponseMetadata

        init(_ model: DeviceModelDescriptor) {
            deviceId = model.deviceID
            kind = model.kind.rawValue
            format = model.format.rawValue
            sha256 = model.sha256
            byteCount = model.byteCount
            sourceRevision = model.sourceRevision
            variants = model.variants
            metadata = model.metadata
        }
    }

    private static func decodeDevicesArguments(
        _ arguments: [String: Value]
    ) throws -> DevicesArguments {
        let allowedKeys: Set<String> =
            switch arguments["operation"] {
            case nil, .string(DevicesOperation.list.rawValue)?: ["operation"]
            case .string(DevicesOperation.start.rawValue)?: ["operation", "deviceId", "coldBoot"]
            default: ["operation", "deviceId"]
            }
        return try TrailMCPArgumentDecoder.decode(
            DevicesArguments.self,
            from: arguments,
            allowedKeys: allowedKeys
        )
    }

    /// Lifecycle never falls back to TRAIL_DEVICE or automatic selection: starting, stopping or
    /// restarting the wrong device is not a recoverable guess.
    private static func requiredDevice(
        _ decoded: DevicesArguments,
        operation: String
    ) throws -> String {
        guard let deviceID = decoded.deviceID, !deviceID.isEmpty else {
            throw TrailMCPArgumentError(message: "Device \(operation) requires deviceId.")
        }
        return deviceID
    }

    private static func sessionsDefinition(
        client: any TrailMCPClient
    ) -> TrailMCPToolDefinition {
        TrailMCPToolDefinition(
            tool: Tool(
                name: "list_sessions",
                title: "List Trail sessions",
                description: "Lists the device sessions currently visible to Trail.",
                inputSchema: TrailMCPSchema.rootObject(),
                annotations: readOnlyAnnotations(title: "List Trail sessions"),
                outputSchema: DeviceSessionSchemas.sessionList
            ),
            handler: { arguments in
                _ = try TrailMCPArgumentDecoder.decode(
                    EmptyArguments.self,
                    from: arguments,
                    allowedKeys: []
                )
                let output = try await client.sessions()
                let noun = pluralized("session", count: output.sessions.count)
                return try TrailMCPResult.success(
                    text: "Found \(output.sessions.count) Trail \(noun).",
                    output: output
                )
            }
        )
    }

    private static func sessionProbeDefinition(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> TrailMCPToolDefinition {
        TrailMCPToolDefinition(
            tool: Tool(
                name: "probe_session",
                title: "Probe a Trail session",
                description:
                    "Acquires, probes, and releases a finite Trail session for a selected device. "
                    + "deviceLock tells whether the device's lock screen holds it back: while "
                    + "locked, screenshots, the screen stream and the gestures and typing tools (tap, type_text, press_key) "
                    + "work, everything else fails with device_not_ready until the device is "
                    + "unlocked. Trail never unlocks it by itself: ask the user to unlock it, or "
                    + "for the PIN to enter it. unlocking means retry in a few seconds.",
                inputSchema: TrailMCPSchema.rootObject(
                    properties: [
                        "deviceId": TrailMCPSchema.string(
                            description:
                                "Optional device selector: canonical ID, short reference, exact name, or unique platform. Overrides TRAIL_DEVICE and automatic selection."
                        )
                    ]
                ),
                annotations: readOnlyAnnotations(title: "Probe a Trail session"),
                outputSchema: DeviceSessionSchemas.sessionProbeResult
            ),
            handler: { arguments in
                let decoded = try TrailMCPArgumentDecoder.decode(
                    SessionProbeArguments.self,
                    from: arguments,
                    allowedKeys: ["deviceId"]
                )
                let deviceID = try client.deviceSelector(
                    explicitDeviceID: decoded.deviceID,
                    environmentDeviceID: environmentDeviceID
                )
                let output = try await client.probeSession(deviceID: deviceID)
                let lock: String = switch output.deviceLock {
                case .locked?:
                    " The device is locked: its lock screen is showing. Screenshots and input "
                        + "work; ask the user to unlock it or for the PIN."
                case .unlocking?:
                    " The device was just unlocked; Trail is preparing it, retry shortly."
                case .unlocked?, nil:
                    ""
                }
                return try TrailMCPResult.success(
                    text: "Probed Trail session \(output.session.sessionID) for \(output.session.deviceID)."
                        + lock,
                    output: output
                )
            }
        )
    }

    private static func readOnlyAnnotations(title: String) -> Tool.Annotations {
        Tool.Annotations(
            title: title,
            readOnlyHint: true,
            destructiveHint: false,
            idempotentHint: true,
            openWorldHint: false
        )
    }

    private static func pluralized(_ noun: String, count: Int) -> String {
        count == 1 ? noun : "\(noun)s"
    }
}

private enum DeviceSessionSchemas {
    static let devicesInput = TrailMCPSchema.rootOneOf([
        TrailMCPSchema.object(
            properties: [
                "operation": TrailMCPSchema.constantString("list"),
            ]
        ),
        lifecycleInput(
            "start",
            extra: [
                "coldBoot": TrailMCPSchema.boolean(
                    description:
                        "Power an Android Emulator on instead of restoring its saved quickboot snapshot (the default after its first boot). Use it when a snapshot restore leaves the guest in a bad state."
                ),
            ]
        ),
        lifecycleInput("stop"),
        lifecycleInput("restart"),
        TrailMCPSchema.object(
            properties: [
                "operation": TrailMCPSchema.constantString("model"),
                "deviceId": TrailMCPSchema.string(
                    description:
                        "Running foldable device whose 3D model to describe: canonical ID, short reference, exact name, or unique platform."
                ),
            ],
            required: ["operation", "deviceId"]
        ),
    ])

    static let devicesOutput = TrailMCPSchema.rootAnyOf([deviceListBrief, powerBrief, deviceModel])

    private static let deviceModel = TrailMCPSchema.object(
        properties: [
            "deviceId": TrailMCPSchema.string(),
            "kind": TrailMCPSchema.string(enum: DeviceModelKind.allCases.map(\.rawValue)),
            "format": TrailMCPSchema.string(enum: DeviceModelFormat.allCases.map(\.rawValue)),
            "sha256": TrailMCPSchema.string(),
            "byteCount": TrailMCPSchema.integer(minimum: 1),
            "sourceRevision": TrailMCPSchema.string(),
            "variants": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "metadata": responseMetadata,
        ],
        required: [
            "deviceId", "kind", "format", "sha256", "byteCount", "sourceRevision", "variants",
            "metadata",
        ]
    )

    /// What `list` returns.
    static let deviceListOutput = TrailMCPSchema.asRoot(deviceListBrief)

    /// What `model` returns.
    static var deviceModelOutput: Value {
        guard case .object(var fields) = deviceModel else { return deviceModel }
        fields["$schema"] = .string(TrailMCPSchema.dialect)
        return .object(fields)
    }

    /// What `start`, `stop` and `restart` return.
    static let lifecycleOutput = TrailMCPSchema.asRoot(powerBrief)

    private static let notConfigured = TrailMCPSchema.array(
        items: TrailMCPSchema.object(
            properties: [
                "adapterId": TrailMCPSchema.string(),
                "platform": TrailMCPSchema.string(
                    enum: [DevicePlatform.ios, .android].map(\.rawValue)
                ),
                "reason": TrailMCPSchema.string(
                    enum: HostPlatformSetupReason.allCases.map(\.rawValue)
                ),
            ],
            required: ["adapterId", "platform", "reason"]
        )
    )

    /// One device of the brief list; its `ref` and `name` are accepted as `deviceId`.
    private static let deviceBrief = TrailMCPSchema.object(
        properties: [
            "ref": TrailMCPSchema.string(),
            "name": TrailMCPSchema.string(),
            "model": TrailMCPSchema.string(description: "Absent when it is the name."),
            "platform": TrailMCPSchema.string(enum: [DevicePlatform.ios, .android].map(\.rawValue)),
            "environment": TrailMCPSchema.string(
                enum: [DeviceEnvironment.simulator, .emulator, .physical].map(\.rawValue)
            ),
            "state": TrailMCPSchema.string(enum: DeviceBriefState.allCases.map(\.rawValue)),
            "use": TrailMCPSchema.string(enum: DeviceBriefUse.allCases.map(\.rawValue)),
            "lock": TrailMCPSchema.string(enum: DeviceLockState.allCases.map(\.rawValue)),
            "transport": TrailMCPSchema.string(enum: DeviceBriefTransport.allCases.map(\.rawValue)),
            "screenReader": TrailMCPSchema.string(enum: ScreenReaderKind.allCases.map(\.rawValue)),
        ],
        required: ["ref", "name", "platform", "environment", "state", "use"]
    )

    private static let deviceListBrief = TrailMCPSchema.object(
        properties: [
            "devices": TrailMCPSchema.array(items: deviceBrief),
            "notConfigured": notConfigured,
            "diagnostics": TrailMCPSchema.array(items: safeDiagnostic),
        ],
        required: ["devices"]
    )

    private static let powerBrief = TrailMCPSchema.object(
        properties: [
            "device": TrailMCPSchema.string(),
            "state": TrailMCPSchema.string(enum: DeviceBriefState.allCases.map(\.rawValue)),
        ],
        required: ["device", "state"]
    )

    private static func lifecycleInput(_ operation: String, extra: [String: Value] = [:]) -> Value {
        TrailMCPSchema.object(
            properties: [
                "operation": TrailMCPSchema.constantString(operation),
                "deviceId": TrailMCPSchema.string(
                    description:
                        "Device to \(operation): canonical ID, short reference, exact name, or unique platform, in any state."
                ),
            ].merging(extra) { current, _ in current },
            required: ["operation", "deviceId"]
        )
    }

    static let sessionList = TrailMCPSchema.rootObject(
        properties: [
            "sessions": TrailMCPSchema.array(items: session),
            "metadata": responseMetadata,
        ],
        required: ["sessions", "metadata"]
    )

    static let sessionProbeResult = TrailMCPSchema.rootObject(
        properties: [
            "session": session,
            "released": TrailMCPSchema.boolean(),
            "roundTripMilliseconds": TrailMCPSchema.number(minimum: 0),
            "deviceLock": TrailMCPSchema.string(
                description:
                    "locked: the lock screen shows (screenshots and input work, the rest waits); unlocking: retry shortly; unlocked: fully usable. Absent when the platform has no such lock.",
                enum: DeviceLockState.allCases.map(\.rawValue)
            ),
            "metadata": responseMetadata,
        ],
        required: ["session", "released", "roundTripMilliseconds", "metadata"]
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

    private static let responseMetadata = TrailMCPSchema.object(
        properties: [
            "protocolVersion": protocolVersion,
            "correlationId": TrailMCPSchema.string(),
        ],
        required: ["protocolVersion", "correlationId"]
    )

    private static let protocolVersion = TrailMCPSchema.object(
        properties: [
            "major": TrailMCPSchema.integer(minimum: 0),
            "minor": TrailMCPSchema.integer(minimum: 0),
        ],
        required: ["major", "minor"]
    )

    private static let session = TrailMCPSchema.object(
        properties: [
            "deviceId": TrailMCPSchema.string(),
            "sessionId": TrailMCPSchema.string(),
            "daemonBootId": TrailMCPSchema.string(),
            "generation": TrailMCPSchema.integer(minimum: 0),
            "bootIdentity": TrailMCPSchema.string(),
            "state": TrailMCPSchema.string(
                enum: [
                    SessionState.creating,
                    .ready,
                    .retiring,
                    .quarantined,
                ].map(\.rawValue)
            ),
            "readiness": TrailMCPSchema.string(
                enum: [
                    SessionReadiness.notProbed,
                    .probing,
                    .ready,
                    .failed,
                ].map(\.rawValue)
            ),
            "owners": TrailMCPSchema.array(items: sessionOwner),
            "claims": TrailMCPSchema.array(items: sessionClaim),
            "refcount": TrailMCPSchema.integer(minimum: 0),
            "health": TrailMCPSchema.string(
                enum: [
                    SessionHealth.healthy,
                    .degraded,
                    .failed,
                    .unknown,
                ].map(\.rawValue)
            ),
            "createdMonotonicNanoseconds": TrailMCPSchema.integer(minimum: 0),
            "idleSinceMonotonicNanoseconds": TrailMCPSchema.integer(minimum: 0),
            "lastFailure": TrailMCPSchema.string(
                enum: TrailClientErrorCode.allCases.map(\.rawValue)
            ),
            "staleReleaseCount": TrailMCPSchema.integer(minimum: 0),
        ],
        required: [
            "deviceId",
            "sessionId",
            "daemonBootId",
            "generation",
            "state",
            "readiness",
            "owners",
            "claims",
            "refcount",
            "health",
            "createdMonotonicNanoseconds",
            "staleReleaseCount",
        ]
    )

    private static let sessionOwner = TrailMCPSchema.object(
        properties: [
            "ownerId": TrailMCPSchema.string(),
            "clientKind": TrailMCPSchema.string(
                enum: TrailClientKind.allCases.map(\.rawValue)
            ),
            "clientInstanceId": TrailMCPSchema.string(),
            "operation": TrailMCPSchema.string(),
            "correlationId": TrailMCPSchema.string(),
            "acquiredMonotonicNanoseconds": TrailMCPSchema.integer(minimum: 0),
        ],
        required: [
            "ownerId",
            "clientKind",
            "clientInstanceId",
            "operation",
            "correlationId",
            "acquiredMonotonicNanoseconds",
        ]
    )

    private static let sessionClaim = TrailMCPSchema.object(
        properties: [
            "claimId": TrailMCPSchema.string(),
            "kind": TrailMCPSchema.string(),
            "ownerId": TrailMCPSchema.string(),
        ],
        required: ["claimId", "kind", "ownerId"]
    )
}
