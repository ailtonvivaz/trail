import MCP
import TrailHost
import TrailClient
import TrailInstallation

/// The running daemon's adapter health and the host's platform readiness. Starting and stopping
/// the daemon stay out of MCP: the server is the daemon's client and would cut itself off.
enum DaemonTool {
    private struct EmptyArguments: Decodable, Sendable {}

    private struct Output: Codable, Sendable {
        let health: DaemonHealth?
        let hostReadiness: HostReadinessReport
    }

    static func definitions(client: any TrailMCPClient) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "get_daemon_status",
                    title: "Inspect the Trail daemon",
                    description:
                        "Reports the running daemon's platform adapters (ready, degraded, unavailable, not configured) and whether \(TrailHostWording.thisHost) can run each platform, with the reason when it cannot.",
                    inputSchema: TrailMCPSchema.rootObject(),
                    annotations: TrailMCPToolSupport.readOnlyAnnotations(
                        title: "Inspect the Trail daemon"
                    ),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    _ = try TrailMCPArgumentDecoder.decode(
                        EmptyArguments.self,
                        from: arguments,
                        allowedKeys: []
                    )
                    let readiness = try await client.hostReadiness()
                    let health = try await client.daemonHealth()
                    let usable = readiness.canUseTrail ? "Trail can run on \(TrailHostWording.thisHost)" : "Trail cannot run on \(TrailHostWording.thisHost)"
                    let adapters = health?.adapters.map { "\($0.adapterID) \($0.status.rawValue)" }
                        .joined(separator: ", ") ?? "daemon not running"
                    return try TrailMCPResult.success(
                        text: "\(usable); adapters: \(adapters).",
                        output: Output(health: health, hostReadiness: readiness)
                    )
                }
            )
        ]
    }

    private static let diagnostic = TrailMCPSchema.object(
        properties: [
            "code": TrailMCPSchema.string(),
            "message": TrailMCPSchema.string(),
            "fields": TrailMCPSchema.array(items: TrailMCPCommonSchemas.errorDetail),
        ],
        required: ["code", "message", "fields"]
    )

    /// One Doctor check: `diagnostic` is present unless it passed.
    private static let readinessCheck = TrailMCPSchema.object(
        properties: [
            "code": TrailMCPSchema.string(),
            "status": TrailMCPSchema.string(enum: ReadinessCheckStatus.allCases.map(\.rawValue)),
            "diagnostic": diagnostic,
        ],
        required: ["code", "status"]
    )

    private static let platform = TrailMCPSchema.string(
        enum: [DevicePlatform.ios, .android].map(\.rawValue)
    )

    private static let outputSchema = TrailMCPSchema.rootObject(
        properties: [
            "health": TrailMCPSchema.object(
                properties: [
                    "daemonBootId": TrailMCPSchema.string(),
                    "adapters": TrailMCPSchema.array(
                        items: TrailMCPSchema.object(
                            properties: [
                                "adapterId": TrailMCPSchema.string(),
                                "status": TrailMCPSchema.string(
                                    enum: ["ready", "degraded", "unavailable", "notConfigured"]
                                ),
                                "diagnostic": diagnostic,
                            ],
                            required: ["adapterId", "status"]
                        )
                    ),
                    "metadata": TrailMCPCommonSchemas.responseMetadata,
                ],
                required: ["daemonBootId", "adapters", "metadata"]
            ),
            "hostReadiness": TrailMCPSchema.object(
                properties: hostReadinessProperties,
                required: hostReadinessRequired
            ),
        ],
        required: ["hostReadiness"]
    )

    /// The canonical Doctor report's fields: nested under `hostReadiness` here, at the root of
    /// `run_doctor`'s output. One definition, so the two tools cannot describe it differently.
    static let hostReadinessRequired = ["canUseTrail", "configurationRequired", "probes", "pollExceptions", "metadata"]

    static let hostReadinessProperties: [String: Value] = [
        "canUseTrail": TrailMCPSchema.boolean(),
        "configurationRequired": TrailMCPSchema.boolean(),
        "probes": TrailMCPSchema.array(
            items: TrailMCPSchema.object(
                properties: [
                    "adapterId": TrailMCPSchema.string(),
                    "platform": platform,
                    "status": TrailMCPSchema.string(
                        enum: ["ready", "blocked", "unavailable", "notConfigured"]
                    ),
                    "availableDeviceCount": TrailMCPSchema.integer(minimum: 0),
                    "diagnostic": diagnostic,
                    "setupReason": TrailMCPSchema.string(
                        enum: HostPlatformSetupReason.allCases.map(\.rawValue)
                    ),
                    "toolchain": TrailMCPSchema.object(
                        properties: [
                            "selection": TrailMCPSchema.string(
                                enum: ["developer_dir", "xcode_select", "android_sdk"]
                            ),
                            "path": TrailMCPSchema.string(),
                            "version": TrailMCPSchema.string(),
                            "build": TrailMCPSchema.string(),
                            "payloadSkew": TrailMCPSchema.object(
                                properties: [
                                    "installedVersion": TrailMCPSchema.string(),
                                    "repairCommand": TrailMCPSchema.string(),
                                ],
                                required: ["installedVersion", "repairCommand"]
                            ),
                        ],
                        required: ["selection", "path", "version"]
                    ),
                    "shellFrameAdvisories": TrailMCPSchema.array(items: shellFrameDiagnosis),
                    "environment": TrailMCPSchema.string(
                        description: "physical: the adapter of real hardware.",
                        enum: [DeviceEnvironment.simulator, .emulator, .physical].map(\.rawValue)
                    ),
                    "hostChecks": TrailMCPSchema.array(items: readinessCheck),
                    "physicalDevices": TrailMCPSchema.array(
                        items: TrailMCPSchema.object(
                            properties: [
                                "deviceId": TrailMCPSchema.string(),
                                "name": TrailMCPSchema.string(),
                                "checks": TrailMCPSchema.array(items: readinessCheck),
                            ],
                            required: ["deviceId", "name", "checks"]
                        )
                    ),
                ],
                required: ["adapterId", "platform", "status", "availableDeviceCount"]
            )
        ),
        // Observations that still read on a timer because the platform has no event for them.
        "pollExceptions": TrailMCPSchema.array(
            items: TrailMCPSchema.object(
                properties: [
                    "code": TrailMCPSchema.string(),
                    "topics": TrailMCPSchema.array(items: TrailMCPSchema.string()),
                    "platforms": TrailMCPSchema.array(items: platform),
                    "intervalMilliseconds": TrailMCPSchema.integer(minimum: 1),
                    "reason": TrailMCPSchema.string(),
                ],
                required: ["code", "topics", "platforms", "intervalMilliseconds", "reason"]
            )
        ),
        "metadata": TrailMCPCommonSchemas.responseMetadata,
    ]

    /// Why a device has, or lacks, its physical shell (`get_device_frame`, Doctor advisories).
    static let shellFrameDiagnosis = TrailMCPSchema.object(
        properties: [
            "deviceId": TrailMCPSchema.string(),
            "state": TrailMCPSchema.string(enum: DeviceShellFrameState.allCases.map(\.rawValue)),
            "hardwareModel": TrailMCPSchema.string(),
            "declaredSkinPath": TrailMCPSchema.string(),
            "repair": TrailMCPSchema.object(
                properties: [
                    "configPath": TrailMCPSchema.string(),
                    "lines": TrailMCPSchema.array(items: TrailMCPSchema.string()),
                    "skinPath": TrailMCPSchema.string(),
                    "artSource": TrailMCPSchema.string(),
                ],
                required: ["configPath", "lines", "skinPath"]
            ),
            "unrepairableReason": TrailMCPSchema.string(
                enum: DeviceShellFrameUnrepairableReason.allCases.map(\.rawValue)
            ),
        ],
        required: ["deviceId", "state"]
    )
}
