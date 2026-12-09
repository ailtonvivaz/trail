import MCP
import TrailClient

/// Reading and changing the system services an iOS Simulator runs.
///
/// The agent may read freely. It must not turn a service on or off on its own judgement: a
/// service that is off is a decision the person made, and an action blocked by one comes back
/// as `simulator_feature_disabled` with the feature to offer them. The tool says so in its own
/// description, because that is the only instruction an agent reliably reads.
enum SimulatorServicesTool {
    fileprivate enum Operation: String, Decodable, Sendable {
        case catalog
        case get
        case enable
        case disable
        case slimNow = "slim_now"
        case restoreStock = "restore_stock"
        case reset
        case measure
        case clearAppleWidgets = "clear_apple_widgets"
        case restoreHomeLayout = "restore_home_layout"
        case cancelHomeLayoutChange = "cancel_home_layout_change"
        case enableAll = "enable_all"
        case disableAll = "disable_all"
    }

    private struct Arguments: Decodable, Sendable {
        let operation: Operation
        let deviceID: String?
        let bundleID: String?
        let feature: String?
        let reason: String?
        let topCount: Int?

        private enum CodingKeys: String, CodingKey {
            case operation
            case deviceID = "deviceId"
            case bundleID = "bundleId"
            case feature
            case reason
            case topCount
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
                    name: "get_simulator_services",
                    title: "Get Simulator system services",
                    description: """
                    Reads the system services Trail runs an iOS Simulator with: catalog, get, measure. \
                    A lean Simulator has services off on purpose, which is why an action can come back as \
                    simulator_feature_disabled naming a feature: report which feature is off and what it \
                    blocks, and change it with set_simulator_services only after the person says yes.

                    get with bundleId also reads what that installed app declares (application): a \
                    feature it declares is one it uses; a feature whose absenceProves is true and that it \
                    does not declare is one it does not use. get also reports Apple's widgets on the home \
                    screen (homeLayout), with what their processes hold while the device runs.
                    """,
                    operations: ["catalog", "get", "measure"]
                ),
                .mutating(
                    name: "set_simulator_services",
                    title: "Set Simulator system services",
                    description: """
                    Changes the system services Trail runs an iOS Simulator with. Ask the person before \
                    turning anything on or off: it changes how their Simulator behaves and is their call, \
                    not yours. Use enable only after they say yes. A slim Simulator runs with every listed \
                    feature off except the ones turned on; enable_all and disable_all switch them all, and \
                    hidden features stay off. cancel_home_layout_change takes back a pending widget clear \
                    before the next boot.
                    """,
                    operations: ["enable", "disable", "slim_now", "enable_all", "disable_all", "cancel_home_layout_change"],
                    destructive: false,
                    idempotent: false
                ),
                .mutating(
                    name: "restore_simulator_services",
                    title: "Restore Simulator system services",
                    description: """
                    Puts the Simulator's system services back: restore_stock returns them to Apple's stock \
                    set, reset clears Trail's choices. Clearing Apple's widgets edits the person's own home \
                    screen, so offer it and use clear_apple_widgets only after they say yes; it lands at the \
                    next boot Trail does, and restore_home_layout puts the copy back after. The wallpaper \
                    picker's gallery goes with the wallpaper feature: off, Trail ends the wallpapers the lock \
                    screen does not show and writes nothing.
                    """,
                    operations: ["restore_stock", "reset", "clear_apple_widgets", "restore_home_layout"],
                    destructive: true,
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
                    name: "set_simulator_services",
                    title: "Simulator system services",
                    description: """
                    Reads and changes the system services Trail runs an iOS Simulator with. \
                    A lean Simulator has services off on purpose, which is why an action can \
                    come back as simulator_feature_disabled naming a feature.

                    Ask the person before turning anything on or off. Turning a service on \
                    changes how their Simulator behaves and is their call, not yours: report \
                    which feature is off and what it blocks, and use enable only after they \
                    say yes. Reading (catalog, get, measure) needs no permission. A slim \
                    Simulator runs with every listed feature off except the ones turned on; \
                    enable_all and disable_all switch them all, and hidden features stay off.

                    get with bundleId also reads what that installed app declares \
                    (application): a feature it declares is one it uses; a feature whose \
                    absenceProves is true and that it does not declare is one it does not use.

                    get also reports Apple's widgets on the home screen (homeLayout), with what \
                    their processes hold while the device runs. Clearing them edits the \
                    person's own home screen, so offer it and use clear_apple_widgets only after \
                    they say yes; it lands at the next boot Trail does, cancel_home_layout_change \
                    takes it back before, and restore_home_layout puts the copy back after. \
                    The wallpaper picker's gallery goes with the wallpaper feature: off, Trail \
                    ends the wallpapers the lock screen does not show and writes nothing.
                    """,
                    inputSchema: SimulatorServicesSchemas.input,
                    annotations: nil,
                    outputSchema: SimulatorServicesSchemas.output
                ),
                handler: { arguments in
                    let decoded = try decode(arguments)

                    if decoded.operation == .catalog {
                        let catalog = try await client.simulatorProfileCatalog()
                        return try TrailMCPResult.success(
                            text: "Catalog v\(catalog.version): \(catalog.features.count) features.",
                            output: catalog
                        )
                    }

                    // `get` is the one operation that answers about Trail as a whole.
                    if decoded.operation == .get, decoded.deviceID == nil,
                       environmentDeviceID == nil
                    {
                        let profile = try await client.simulatorProfile(deviceID: nil, bundleID: nil)
                        return try TrailMCPResult.success(
                            text: summary(profile),
                            output: try TrailMCPResult.isoDated(profile)
                        )
                    }

                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )

                    switch decoded.operation {
                    case .catalog:
                        preconditionFailure("The catalog is answered before a device is selected.")
                    case .get:
                        let profile = try await client.simulatorProfile(
                            deviceID: deviceID,
                            bundleID: decoded.bundleID
                        )
                        return try TrailMCPResult.success(
                            text: summary(profile),
                            output: try TrailMCPResult.isoDated(profile)
                        )
                    case .enable, .disable:
                        guard let feature = decoded.feature else {
                            throw TrailMCPArgumentError(
                                message: "Turning a Simulator service on or off requires feature."
                            )
                        }
                        let on = decoded.operation == .enable
                        let change: TrailSimulatorProfileChange = on
                            ? .enableFeature(feature, reason: decoded.reason ?? "agent")
                            : .disableFeature(feature, reason: decoded.reason ?? "agent")
                        let profile = try await client.changeSimulatorProfile(
                            change,
                            deviceID: deviceID
                        )
                        return try TrailMCPResult.success(
                            text: "\(feature) is now \(on ? "on" : "off") on \(deviceID).",
                            output: try TrailMCPResult.isoDated(profile)
                        )
                    case .slimNow:
                        let profile = try await client.changeSimulatorProfile(
                            .slimNow,
                            deviceID: deviceID
                        )
                        return try TrailMCPResult.success(
                            text: "Slimmed \(deviceID) in place. \(summary(profile))",
                            output: try TrailMCPResult.isoDated(profile)
                        )
                    case .restoreStock:
                        let profile = try await client.changeSimulatorProfile(
                            .restoreStock,
                            deviceID: deviceID
                        )
                        return try TrailMCPResult.success(
                            text: "Every service is back on \(deviceID) for this session.",
                            output: try TrailMCPResult.isoDated(profile)
                        )
                    case .reset:
                        let profile = try await client.changeSimulatorProfile(
                            .resetDevice,
                            deviceID: deviceID
                        )
                        return try TrailMCPResult.success(
                            text: "\(deviceID) follows the global Simulator profile again.",
                            output: try TrailMCPResult.isoDated(profile)
                        )
                    case .clearAppleWidgets, .restoreHomeLayout:
                        let clear = decoded.operation == .clearAppleWidgets
                        let profile = try await client.changeSimulatorProfile(
                            clear ? .clearAppleWidgets : .restoreHomeLayout,
                            deviceID: deviceID
                        )
                        return try TrailMCPResult.success(
                            text: clear
                                ? "Apple's widgets come off \(deviceID)'s home screen at the next boot Trail does; a copy is kept."
                                : "\(deviceID)'s home screen from before the clear comes back at the next boot Trail does.",
                            output: try TrailMCPResult.isoDated(profile)
                        )
                    case .cancelHomeLayoutChange:
                        let profile = try await client.changeSimulatorProfile(
                            .cancelHomeLayoutChange,
                            deviceID: deviceID
                        )
                        return try TrailMCPResult.success(
                            text: "The home screen change waiting on \(deviceID) was taken back.",
                            output: try TrailMCPResult.isoDated(profile)
                        )
                    case .enableAll, .disableAll:
                        let on = decoded.operation == .enableAll
                        let profile = try await client.changeSimulatorProfile(
                            .setAll(enabled: on, reason: decoded.reason ?? "agent"),
                            deviceID: deviceID
                        )
                        return try TrailMCPResult.success(
                            text: "Every listed service is now \(on ? "on" : "off") on \(deviceID). \(summary(profile))",
                            output: try TrailMCPResult.isoDated(profile)
                        )
                    case .measure:
                        let measurement = try await client.measureSimulatorProfile(
                            deviceID: deviceID,
                            topCount: decoded.topCount ?? 0
                        )
                        return try TrailMCPResult.success(
                            text: measurementSummary(measurement),
                            output: measurement
                        )
                    }
                }
            )
        ]
    }

    private static func summary(_ profile: TrailSimulatorProfile) -> String {
        var text = profile.slimEnabled
            ? "Trail slims Simulators."
            : "Simulators run stock."
        if let state = profile.state {
            text += " \(profile.deviceID ?? "device") is \(state.condition.rawValue)"
            text += " with \(state.effectiveDisabled.count) services off."
        }
        if !profile.notices.isEmpty {
            let features = profile.notices.map(\.feature).joined(separator: ", ")
            text += " Waiting on the person: \(features)."
        }
        if let layout = profile.homeLayout {
            switch layout.pending {
            case .clearAppleWidgets:
                text += " Apple's widgets come off the home screen at the next boot."
            case .restore:
                text += " The home screen comes back at the next boot."
            case nil:
                if let count = layout.appleWidgets, count > 0 {
                    let holding = layout.appleWidgetsFootprintBytes.map { ", holding \($0 / 1_048_576) MB" } ?? ""
                    text += " \(count) Apple widget(s) on the home screen\(holding); ask before clear_apple_widgets."
                }
            }
        }
        return text
    }

    private static func measurementSummary(_ measurement: TrailSimulatorMeasurement) -> String {
        guard measurement.booted, let count = measurement.processCount else {
            return "\(measurement.deviceID) is not booted."
        }
        let megabytes = (measurement.physicalFootprintBytes ?? 0) / 1_048_576
        return "\(measurement.deviceID): \(count) processes, \(megabytes) MB."
    }

    private static func decode(_ arguments: [String: Value]) throws -> Arguments {
        let operation = try operation(in: arguments)
        let allowedKeys: Set<String> =
            switch operation {
            case .catalog:
                ["operation"]
            case .get:
                ["operation", "deviceId", "bundleId"]
            case .slimNow, .restoreStock, .reset, .clearAppleWidgets, .restoreHomeLayout,
                 .cancelHomeLayoutChange:
                ["operation", "deviceId"]
            case .enable, .disable:
                ["operation", "deviceId", "feature", "reason"]
            case .enableAll, .disableAll:
                ["operation", "deviceId", "reason"]
            case .measure:
                ["operation", "deviceId", "topCount"]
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
                message: "Simulator services operation must be catalog, get, enable, disable, "
                    + "slim_now, restore_stock, reset, measure, clear_apple_widgets, "
                    + "restore_home_layout, cancel_home_layout_change, enable_all, or disable_all."
            )
        }
        return operation
    }
}

private enum SimulatorServicesSchemas {
    static let input = TrailMCPSchema.rootOneOf([
        TrailMCPSchema.object(
            properties: ["operation": TrailMCPSchema.constantString("catalog")],
            required: ["operation"]
        ),
        operationInput(.get, properties: ["bundleId": TrailMCPSchema.string()]),
        operationInput(
            .enable,
            properties: [
                "feature": TrailMCPSchema.string(),
                "reason": TrailMCPSchema.string(),
            ],
            required: ["feature"]
        ),
        operationInput(
            .disable,
            properties: [
                "feature": TrailMCPSchema.string(),
                "reason": TrailMCPSchema.string(),
            ],
            required: ["feature"]
        ),
        operationInput(.slimNow),
        operationInput(.restoreStock),
        operationInput(.reset),
        operationInput(.clearAppleWidgets),
        operationInput(.restoreHomeLayout),
        operationInput(.cancelHomeLayoutChange),
        operationInput(.enableAll, properties: ["reason": TrailMCPSchema.string()]),
        operationInput(.disableAll, properties: ["reason": TrailMCPSchema.string()]),
        operationInput(
            .measure,
            properties: ["topCount": TrailMCPSchema.integer(minimum: 0)]
        ),
    ])

    /// One schema for every answer: the catalog, a profile and a measurement each fill their own
    /// part of it, so an agent reads one shape whatever it asked for.
    static let output = TrailMCPSchema.rootObject(
        properties: [
            "version": TrailMCPSchema.integer(minimum: 0),
            "validatedRuntimeBuilds": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "features": TrailMCPSchema.array(items: feature),
            "slimEnabled": TrailMCPSchema.boolean(),
            "deviceID": TrailMCPSchema.string(),
            "application": application,
            "settings": settings,
            "state": state,
            "notices": TrailMCPSchema.array(items: notice),
            "homeLayout": homeLayout,
            "booted": TrailMCPSchema.boolean(),
            "processCount": TrailMCPSchema.integer(minimum: 0),
            "physicalFootprintBytes": TrailMCPSchema.integer(minimum: 0),
            "heaviest": TrailMCPSchema.array(items: process),
            "hostLoadAverage1m": TrailMCPSchema.number(),
            "hostSwapUsedBytes": TrailMCPSchema.integer(minimum: 0),
        ],
        required: []
    )

    private static let feature = TrailMCPSchema.object(
        properties: [
            "id": TrailMCPSchema.string(),
            "group": TrailMCPSchema.string(),
            "requires": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "labels": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "hidden": TrailMCPSchema.boolean(),
            "absenceProves": TrailMCPSchema.boolean(),
            "isDeviceFeature": TrailMCPSchema.boolean(),
        ],
        required: ["id", "group", "requires", "labels", "hidden", "absenceProves", "isDeviceFeature"]
    )

    private static let application = TrailMCPSchema.object(
        properties: [
            "bundleID": TrailMCPSchema.string(),
            "features": TrailMCPSchema.array(items: TrailMCPSchema.object(
                properties: [
                    "feature": TrailMCPSchema.string(),
                    "evidence": TrailMCPSchema.string(),
                ],
                required: ["feature", "evidence"]
            )),
        ],
        required: ["bundleID", "features"]
    )

    private static let homeLayout = TrailMCPSchema.object(
        properties: [
            "appleWidgets": TrailMCPSchema.integer(minimum: 0),
            "pending": TrailMCPSchema.string(enum: ["clear_apple_widgets", "restore"]),
            "canRestore": TrailMCPSchema.boolean(),
            "appleWidgetsFootprintBytes": TrailMCPSchema.integer(minimum: 0),
        ],
        required: ["canRestore"]
    )

    private static let settings = TrailMCPSchema.object(
        properties: [
            "slimEnabled": TrailMCPSchema.boolean(),
            "enabledFeatures": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "disabledFeatures": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "keepLabels": TrailMCPSchema.array(items: TrailMCPSchema.string()),
        ],
        required: ["slimEnabled"]
    )

    private static let state = TrailMCPSchema.object(
        properties: [
            "condition": TrailMCPSchema.string(enum: [
                "stock", "slim", "undoing", "ineffective", "unsupported-runtime",
                "foreign-overrides",
            ]),
            "phase": TrailMCPSchema.string(enum: ["boot", "live"]),
            "desiredDisabled": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "effectiveDisabled": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "lost": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "runningButDisabled": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "missingInRuntime": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "liveEnabledFeatures": TrailMCPSchema.array(items: enablement),
            "catalogVersion": TrailMCPSchema.integer(minimum: 0),
            "runtimeBuild": TrailMCPSchema.string(),
        ],
        required: ["condition", "catalogVersion", "runtimeBuild"]
    )

    private static let enablement = TrailMCPSchema.object(
        properties: [
            "feature": TrailMCPSchema.string(),
            "reason": TrailMCPSchema.string(),
            "decidedAt": TrailMCPSchema.string(),
        ],
        required: ["feature", "reason", "decidedAt"]
    )

    private static let notice = TrailMCPSchema.object(
        properties: [
            "feature": TrailMCPSchema.string(),
            "origin": TrailMCPSchema.string(enum: ["action", "application"]),
            "bundleID": TrailMCPSchema.string(),
            "evidence": TrailMCPSchema.string(),
            "raisedAt": TrailMCPSchema.string(),
        ],
        required: ["feature", "origin", "evidence", "raisedAt"]
    )

    private static let process = TrailMCPSchema.object(
        properties: [
            "pid": TrailMCPSchema.integer(minimum: 0),
            "name": TrailMCPSchema.string(),
            "physicalFootprintBytes": TrailMCPSchema.integer(minimum: 0),
        ],
        required: ["pid", "name", "physicalFootprintBytes"]
    )

    private static func operationInput(
        _ operation: SimulatorServicesTool.Operation,
        properties: [String: Value] = [:],
        required: [String] = []
    ) -> Value {
        TrailMCPSchema.object(
            properties: TrailMCPToolSupport.inputProperties(
                ["operation": TrailMCPSchema.constantString(operation.rawValue)]
                    .merging(properties) { _, replacement in replacement }
            ),
            required: ["operation"] + required
        )
    }
}
