import Foundation
import MCP
import TrailClient

/// Language, region, time zone and time of a device: the same operations as `trail regional`
/// and the Desktop's Info.
enum RegionalTool {
    fileprivate enum Operation: String, Decodable, Sendable {
        case get
        case set
    }

    private struct Arguments: Decodable, Sendable {
        let operation: Operation
        let deviceID: String?
        let languages: [String]?
        let region: String?
        let timeZone: String?
        let time: String?
        let timeMode: String?
        let relaunchArguments: [String]?
        let dryRun: Bool?

        private enum CodingKeys: String, CodingKey {
            case operation
            case deviceID = "deviceId"
            case languages, region, timeZone, time, timeMode, relaunchArguments, dryRun
        }
    }

    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
            only: unsplitDefinitions(client: client, environmentDeviceID: environmentDeviceID),
            into: [
                .readOnly(
                    name: "get_regional_settings",
                    title: "Get language, region and time",
                    description: "Reads a Trail device's languages, region, time zone and time, and the time "
                        + "modes it takes. Change them with set_regional_settings.",
                    operations: ["get"],
                    outputSchema: TrailMCPToolSplitter.outputBranches(RegionalSchemas.output, [0])
                ),
                .mutating(
                    name: "set_regional_settings",
                    title: "Set language, region and time",
                    description: "Changes a Trail device's languages, region, time zone or time together. "
                        + "timeZone and time take \"automatic\". iOS restarts the home screen for language, "
                        + "region or zone and reopens the app under test when it was open (receipt says so); "
                        + "its clock is the Mac's, so a custom time goes on the status bar (timeMode statusBar). "
                        + "Android applies live (timeMode manual). A physical iPhone takes one language "
                        + "(restarts the home screen), the region at once; its time zone is read only "
                        + "(any timeZone change is refused with reason ios_device_time_zone_not_settable, before "
                        + "anything is written; capabilities.readOnlyFields lists timeZone). "
                        + "dryRun: effect only, nothing changes.",
                    operations: ["set"],
                    // The change stays on the device with no restoration, and a language, region or
                    // zone change restarts iOS's home screen on every call.
                    destructive: true,
                    idempotent: false,
                    outputSchema: TrailMCPToolSplitter.outputBranches(RegionalSchemas.output, [1])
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
                    name: "trail_regional",
                    title: "Manage language, region and time",
                    description: "Reads or changes a Trail device's language, region, time zone and time.",
                    inputSchema: RegionalSchemas.input,
                    annotations: nil,
                    outputSchema: RegionalSchemas.output
                ),
                handler: { arguments in
                    let decoded = try decode(arguments)
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )
                    switch decoded.operation {
                    case .get:
                        let output = try await client.regionalSettings(deviceID: deviceID)
                        return try TrailMCPResult.success(
                            text: "Read language, region and time of \(output.deviceID).",
                            output: output
                        )
                    case .set:
                        let changes = try await changes(decoded, deviceID: deviceID, client: client)
                        let output = decoded.dryRun == true
                            ? try await client.previewRegionalChanges(deviceID: deviceID, changes: changes)
                            : try await client.applyRegionalChanges(
                                deviceID: deviceID,
                                changes: changes,
                                relaunchArguments: decoded.relaunchArguments ?? []
                            )
                        return try TrailMCPResult.success(text: summary(output), output: output)
                    }
                }
            ),
        ]
    }

    private static func changes(
        _ arguments: Arguments,
        deviceID: String,
        client: any TrailMCPClient
    ) async throws -> RegionalChanges {
        // A mode with no custom time would be dropped silently.
        if arguments.timeMode != nil, arguments.time == nil || arguments.time == "automatic" {
            throw TrailMCPArgumentError(message: "timeMode needs a custom time.")
        }
        var changes = RegionalChanges(
            languages: arguments.languages,
            region: arguments.region,
            timeZone: arguments.timeZone.map { $0 == "automatic" ? .automatic : .identifier($0) }
        )
        if let time = arguments.time {
            if time == "automatic" {
                changes.clock = .automatic
            } else {
                guard let date = parseTime(time) else {
                    throw TrailMCPArgumentError(
                        message: "time takes ISO 8601 with a zone (2026-12-24T23:59:00-03:00) or \"automatic\"."
                    )
                }
                let modes = try await client.regionalSettings(deviceID: deviceID)
                    .settings.capabilities.timeModes.filter(\.usesCustomTime)
                changes.clock = RegionalClock(mode: try customMode(arguments.timeMode, modes: modes), customTime: date)
            }
        }
        guard !changes.isEmpty else {
            throw TrailMCPArgumentError(message: "set takes at least one of languages, region, timeZone or time.")
        }
        return changes
    }

    private static func parseTime(_ text: String) -> Date? {
        (try? Date.ISO8601FormatStyle.iso8601.parse(text))
            ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
    }

    private static func customMode(_ name: String?, modes: [RegionalTimeMode]) throws -> RegionalTimeMode {
        guard !modes.isEmpty else {
            throw TrailClientError(
                code: .capabilityUnavailable,
                message: "This device keeps automatic time; it takes no custom time."
            )
        }
        let names = modes.map(\.rawValue).joined(separator: " or ")
        if let name {
            guard let mode = RegionalTimeMode(rawValue: name), modes.contains(mode) else {
                throw TrailMCPArgumentError(message: "This device takes timeMode \(names).")
            }
            return mode
        }
        guard modes.count == 1, let only = modes.first else {
            throw TrailMCPArgumentError(message: "Choose timeMode \(names).")
        }
        return only
    }

    private static func summary(_ output: RegionalChangeResult) -> String {
        if output.pending.isEmpty { return "Nothing to change on \(output.deviceID): it already has it." }
        guard let receipt = output.receipt else {
            return "Would change \(output.deviceID); restarts home screen: \(output.effect.restartsHomeScreen), "
                + "reopens app: \(output.effect.relaunchesApplication)."
        }
        var text = "Changed \(output.deviceID)."
        if receipt.restartedHomeScreen { text += " Home screen restarted." }
        if let app = receipt.relaunchedApplicationID { text += " Reopened \(app)." }
        return text
    }

    private static func decode(_ arguments: [String: Value]) throws -> Arguments {
        guard case .string(let raw)? = arguments["operation"], let operation = Operation(rawValue: raw) else {
            throw TrailMCPArgumentError(message: "Regional operation must be get or set.")
        }
        let allowedKeys: Set<String> = switch operation {
        case .get: ["operation", "deviceId"]
        case .set: [
                "operation", "deviceId", "languages", "region", "timeZone", "time", "timeMode",
                "relaunchArguments", "dryRun",
            ]
        }
        return try TrailMCPArgumentDecoder.decode(Arguments.self, from: arguments, allowedKeys: allowedKeys)
    }
}

private enum RegionalSchemas {
    static let input = TrailMCPSchema.rootOneOf([
        operationInput(.get),
        operationInput(.set, properties: [
            "languages": TrailMCPSchema.array(
                items: TrailMCPSchema.string(maximumLength: 64),
                maximumItems: 16,
                description: "Preferred languages, BCP 47, in order (pt-BR, en-US)."
            ),
            "region": TrailMCPSchema.string(description: "ISO 3166-1 region (BR). iOS only.", maximumLength: 8),
            "timeZone": TrailMCPSchema.string(
                description: "IANA zone (America/Sao_Paulo) or \"automatic\".",
                maximumLength: 64
            ),
            "time": TrailMCPSchema.string(
                description: "ISO 8601 with a zone (2026-12-24T23:59:00-03:00) or \"automatic\".",
                maximumLength: 64
            ),
            "timeMode": TrailMCPSchema.string(
                description: "Where a custom time goes; default the device's only one.",
                enum: ["statusBar", "application", "manual"]
            ),
            "relaunchArguments": TrailMCPSchema.array(
                items: TrailMCPSchema.string(maximumLength: 1_024),
                maximumItems: 64,
                description: "Launch arguments the app under test reopens with."
            ),
            "dryRun": TrailMCPSchema.boolean(description: "Say what would change and its effect; change nothing."),
        ]),
    ])

    static let output = TrailMCPSchema.rootAnyOf([
        TrailMCPSchema.object(
            properties: baseProperties.merging(["settings": settings]) { _, replacement in replacement },
            required: baseRequired + ["settings"]
        ),
        TrailMCPSchema.object(
            properties: baseProperties.merging([
                "settings": settings,
                "pending": changes,
                "effect": TrailMCPSchema.object(
                    properties: [
                        "restartsHomeScreen": TrailMCPSchema.boolean(),
                        "relaunchesApplication": TrailMCPSchema.boolean(),
                    ],
                    required: ["restartsHomeScreen", "relaunchesApplication"]
                ),
                "receipt": TrailMCPSchema.object(
                    properties: [
                        "restartedHomeScreen": TrailMCPSchema.boolean(),
                        "relaunchedApplicationID": TrailMCPSchema.string(),
                    ],
                    required: ["restartedHomeScreen"]
                ),
            ]) { _, replacement in replacement },
            required: baseRequired + ["settings", "pending", "effect"]
        ),
    ])

    private static let timeModes = ["automatic", "statusBar", "application", "manual"]
    private static let fields = ["languages", "region", "timeZone", "applicationTime"]

    private static let timeZone = TrailMCPSchema.object(
        properties: ["automatic": TrailMCPSchema.boolean(), "identifier": TrailMCPSchema.string()]
    )

    private static let clock = TrailMCPSchema.object(
        properties: [
            "mode": TrailMCPSchema.string(enum: timeModes),
            "customTime": TrailMCPSchema.string(),
        ],
        required: ["mode"]
    )

    private static let settings = TrailMCPSchema.object(
        properties: [
            "languages": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "region": TrailMCPSchema.string(),
            "timeZone": timeZone,
            "effectiveTimeZone": TrailMCPSchema.string(),
            "clock": clock,
            "deviceTime": TrailMCPSchema.string(),
            "capabilities": TrailMCPSchema.object(
                properties: [
                    "platform": TrailMCPSchema.string(enum: ["iOSSimulator", "androidEmulator", "androidDevice", "iOSDevice"]),
                    "regionIsIndependent": TrailMCPSchema.boolean(),
                    "timeModes": TrailMCPSchema.array(items: TrailMCPSchema.string(enum: timeModes)),
                    "homeScreenRestartFields": TrailMCPSchema.array(items: TrailMCPSchema.string(enum: fields)),
                    "applicationRelaunchFields": TrailMCPSchema.array(items: TrailMCPSchema.string(enum: fields)),
                    "readOnlyFields": TrailMCPSchema.array(items: TrailMCPSchema.string(enum: fields)),
                    "supported": TrailMCPSchema.object(
                        properties: [
                            "languages": TrailMCPSchema.array(items: TrailMCPSchema.string()),
                            "regions": TrailMCPSchema.array(items: TrailMCPSchema.string()),
                            "languageRegions": TrailMCPSchema.array(items: TrailMCPSchema.object(
                                properties: [
                                    "language": TrailMCPSchema.string(),
                                    "regions": TrailMCPSchema.array(items: TrailMCPSchema.string()),
                                ],
                                required: ["language", "regions"]
                            )),
                            "timeZones": TrailMCPSchema.array(items: TrailMCPSchema.string()),
                        ],
                        required: []
                    ),
                ],
                required: [
                    "platform", "regionIsIndependent", "timeModes",
                    "homeScreenRestartFields", "applicationRelaunchFields",
                ]
            ),
        ],
        required: ["languages", "timeZone", "effectiveTimeZone", "clock", "deviceTime", "capabilities"]
    )

    private static let changes = TrailMCPSchema.object(
        properties: [
            "languages": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "region": TrailMCPSchema.string(),
            "timeZone": timeZone,
            "clock": clock,
        ]
    )

    private static let baseProperties: [String: Value] = [
        // Regional result models use synthesized CodingKeys for these properties.
        "deviceID": TrailMCPSchema.string(),
        "sessionID": TrailMCPSchema.string(),
        "generation": TrailMCPSchema.integer(minimum: 0),
        "metadata": TrailMCPCommonSchemas.responseMetadata,
    ]

    private static let baseRequired = ["deviceID", "sessionID", "generation", "metadata"]

    private static func operationInput(
        _ operation: RegionalTool.Operation,
        properties: [String: Value] = [:]
    ) -> Value {
        TrailMCPSchema.object(
            properties: TrailMCPToolSupport.inputProperties(
                ["operation": TrailMCPSchema.constantString(operation.rawValue)]
                    .merging(properties) { _, replacement in replacement }
            ),
            required: ["operation"]
        )
    }
}
