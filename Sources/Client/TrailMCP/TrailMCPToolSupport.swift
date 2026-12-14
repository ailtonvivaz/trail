import MCP
import TrailClient
import TrailToolCalls

enum TrailMCPToolSupport {
    /// A query written as text, like the CLI's argument: `@e3` names an element of the last screen
    /// read, any other text is the element's value. Rewritten as the query object every tool reads,
    /// at `query`, `within` and `until.query`.
    static func textQueries(_ arguments: [String: Value]) -> [String: Value] {
        var arguments = arguments
        for key in ["query", "within"] {
            if let value = arguments[key] { arguments[key] = queryObject(value) }
        }
        if case var .object(until)? = arguments["until"], let query = until["query"] {
            until["query"] = queryObject(query)
            arguments["until"] = .object(until)
        }
        return arguments
    }

    static func queryObject(_ value: Value) -> Value {
        guard case let .string(text) = value, !text.isEmpty else { return value }
        return ToolCallVariables.isElementReference(text)
            ? .object(["elementId": .string(String(text.dropFirst()))])
            : .object(["value": .string(text)])
    }

    static let deviceIDSchema = TrailMCPSchema.string(
        description:
            "ID, short reference, exact name or unique platform. Overrides the session default for this call."
    )

    static func inputProperties(
        _ properties: [String: Value] = [:]
    ) -> [String: Value] {
        ["deviceId": deviceIDSchema].merging(properties) { _, replacement in replacement }
    }

    static func selectedDevice(
        explicitDeviceID: String?,
        environmentDeviceID: String?,
        client: any TrailMCPClient
    ) throws -> String {
        try client.deviceSelector(
            explicitDeviceID: explicitDeviceID,
            environmentDeviceID: environmentDeviceID
        )
    }

    /// Every published tool states all four hints explicitly (a client treats a missing one as the
    /// spec default: destructive, non-idempotent, open world), and `TrailMCPToolContractTests` pins it.
    ///
    /// `openWorldHint` is "this tool talks to entities outside the local system". Trail's tools only
    /// reach the device it drives (a Simulator, an Emulator, a phone on the user's cable or network),
    /// the local daemon and files on this Mac, so every helper below says `false`. A tool that reached
    /// the internet or another person's machine on its own would pass `openWorld: true` here.
    static func readOnlyAnnotations(title: String, openWorld: Bool = false) -> Tool.Annotations {
        .init(
            title: title,
            readOnlyHint: true,
            destructiveHint: false,
            idempotentHint: true,
            openWorldHint: openWorld
        )
    }

    /// Every changing tool states both hints on purpose: `destructive` only when an operation deletes
    /// something saved (an app's data, a Capture, a stored place), `idempotent` only when repeating
    /// every operation with the same arguments is safe. Clients act on them: Claude Code repeats an
    /// idempotent call after a dropped connection; clients confirm destructive tools.
    static func mutatingAnnotations(
        title: String,
        destructive: Bool,
        idempotent: Bool,
        openWorld: Bool = false
    ) -> Tool.Annotations {
        .init(
            title: title,
            readOnlyHint: false,
            destructiveHint: destructive,
            idempotentHint: idempotent,
            openWorldHint: openWorld
        )
    }
}

enum TrailMCPCommonSchemas {
    /// The device's screen reader, as receipts, snapshots and the device list carry it.
    static let screenReaderState = TrailMCPSchema.object(
        properties: [
            "enabled": TrailMCPSchema.boolean(),
            "reader": TrailMCPSchema.string(enum: ScreenReaderKind.allCases.map(\.rawValue)),
            "variant": TrailMCPSchema.string(enum: ScreenReaderVariant.allCases.map(\.rawValue)),
            "installedVariants": TrailMCPSchema.array(
                items: TrailMCPSchema.string(enum: ScreenReaderVariant.allCases.map(\.rawValue))
            ),
        ],
        required: ["enabled", "reader"]
    )

    static let responseMetadata = TrailMCPSchema.object(
        properties: [
            "protocolVersion": TrailMCPSchema.object(
                properties: [
                    "major": TrailMCPSchema.integer(minimum: 0),
                    "minor": TrailMCPSchema.integer(minimum: 0),
                ],
                required: ["major", "minor"]
            ),
            "correlationId": TrailMCPSchema.string(),
        ],
        required: ["protocolVersion", "correlationId"]
    )

    /// Display a geometry was measured on (foldable posture, native-buffer rotation).
    static let screenDisplay = TrailMCPSchema.object(
        properties: [
            "identifier": TrailMCPSchema.integer(minimum: 0),
            "panelCount": TrailMCPSchema.integer(minimum: 1),
            "posture": TrailMCPSchema.string(enum: DevicePosture.allCases.map(\.rawValue)),
            "nativePixelSize": TrailMCPSchema.object(
                properties: [
                    "width": TrailMCPSchema.integer(minimum: 0),
                    "height": TrailMCPSchema.integer(minimum: 0),
                ],
                required: ["width", "height"]
            ),
            "contentRotation": TrailMCPSchema.integer(minimum: 0),
        ],
        required: ["identifier", "panelCount", "nativePixelSize", "contentRotation"]
    )

    /// The display's official rounded-corner radii in upright pixels.
    static let screenCornerRadii = TrailMCPSchema.object(
        properties: [
            "topLeft": TrailMCPSchema.number(minimum: 0),
            "topRight": TrailMCPSchema.number(minimum: 0),
            "bottomRight": TrailMCPSchema.number(minimum: 0),
            "bottomLeft": TrailMCPSchema.number(minimum: 0),
        ],
        required: ["topLeft", "topRight", "bottomRight", "bottomLeft"]
    )

    static let errorDetail = TrailMCPSchema.object(
        properties: [
            "key": TrailMCPSchema.string(),
            "value": TrailMCPSchema.string(),
        ],
        required: ["key", "value"]
    )

    static let safeDiagnostic = TrailMCPSchema.object(
        properties: [
            "code": TrailMCPSchema.string(),
            "message": TrailMCPSchema.string(),
            "fields": TrailMCPSchema.array(items: errorDetail),
        ],
        required: ["code", "message", "fields"]
    )

    static let diagnostics = TrailMCPSchema.array(items: safeDiagnostic)

    static let screenRect = TrailMCPSchema.object(
        properties: [
            "x": TrailMCPSchema.number(),
            "y": TrailMCPSchema.number(),
            "width": TrailMCPSchema.number(minimum: 0),
            "height": TrailMCPSchema.number(minimum: 0),
        ],
        required: ["x", "y", "width", "height"]
    )

    static let screenGeometry = TrailMCPSchema.object(
        properties: [
            "viewportInScreenPoints": screenRect,
            "pixelSize": TrailMCPSchema.object(
                properties: [
                    "width": TrailMCPSchema.integer(minimum: 0),
                    "height": TrailMCPSchema.integer(minimum: 0),
                ],
                required: ["width", "height"]
            ),
            "scale": TrailMCPSchema.number(minimum: 0),
            "orientation": TrailMCPSchema.string(enum: ScreenOrientation.allCases.map(\.rawValue)),
            "devicePhysicalOrientation": TrailMCPSchema.string(
                enum: DevicePhysicalOrientation.allCases.map(\.rawValue)
            ),
            "display": screenDisplay,
            "cornerRadii": screenCornerRadii,
        ],
        required: ["viewportInScreenPoints", "scale", "orientation"]
    )

    /// The Runtime-owned agent projection: the only perception shape MCP emits, whether from
    /// `snapshot` or as the terminal snapshot of the input and wait tools.
    /// Elements are flat (no parent links); `stableId` is the grounding reference.
    static let agentPerceptionSnapshotProperties: [String: Value] = [
        "snapshotId": TrailMCPSchema.string(),
        "projection": TrailMCPSchema.constantString(PerceptionProjection.agent.rawValue),
        "deviceId": TrailMCPSchema.string(),
        "applicationId": TrailMCPSchema.string(),
        "geometry": screenGeometry,
        "quality": TrailMCPSchema.string(enum: PerceptionQuality.allCases.map(\.rawValue)),
        "truncated": TrailMCPSchema.boolean(),
        "truncationReason": TrailMCPSchema.string(),
        "omittedElementCount": TrailMCPSchema.integer(minimum: 0),
        "keyboardVisible": TrailMCPSchema.boolean(),
        "readiness": TrailMCPSchema.string(enum: PerceptionReadiness.allCases.map(\.rawValue)),
        "elements": TrailMCPSchema.array(items: agentPerceptionElement, maximumItems: 128),
        "offscreen": TrailMCPSchema.array(items: offscreenHint, maximumItems: 4),
        "presence": TrailMCPSchema.string(enum: ApplicationPresence.allCases.map(\.rawValue)),
        "screenReader": screenReaderState,
        "sessionId": TrailMCPSchema.string(),
        "generation": TrailMCPSchema.integer(minimum: 0),
        "mutationSequence": TrailMCPSchema.integer(minimum: 0),
        "capturedAtMonotonicNanoseconds": TrailMCPSchema.integer(minimum: 0),
        "semanticFingerprint": TrailMCPSchema.string(),
        "metadata": responseMetadata,
    ]

    /// Text the agent projection shows is cut to 80 characters, ending in `…`.
    private static let clippedText = 80

    private static let offscreenHint = TrailMCPSchema.object(
        properties: [
            "side": TrailMCPSchema.string(enum: PerceptionOffscreenSide.allCases.map(\.rawValue)),
            "count": TrailMCPSchema.integer(minimum: 1),
            "labels": TrailMCPSchema.array(
                items: TrailMCPSchema.string(maximumLength: clippedText),
                maximumItems: 5
            ),
        ],
        required: ["side", "count", "labels"]
    )

    private static let agentPerceptionElement = TrailMCPSchema.object(
        properties: [
            "elementId": TrailMCPSchema.string(),
            "stableId": TrailMCPSchema.string(),
            "index": TrailMCPSchema.integer(minimum: 0),
            "depth": TrailMCPSchema.integer(minimum: 0, maximum: 0),
            "role": TrailMCPSchema.string(enum: PerceptionRole.allCases.map(\.rawValue)),
            "platformRole": TrailMCPSchema.string(maximumLength: clippedText),
            "accessibilityIdentifier": TrailMCPSchema.string(),
            "label": TrailMCPSchema.string(maximumLength: clippedText),
            "title": TrailMCPSchema.string(maximumLength: clippedText),
            "value": TrailMCPSchema.string(maximumLength: clippedText),
            "placeholder": TrailMCPSchema.string(maximumLength: clippedText),
            "frameInScreenPoints": screenRect,
            "enabled": TrailMCPSchema.boolean(),
            "focused": TrailMCPSchema.boolean(),
            "selected": TrailMCPSchema.boolean(),
            "heading": TrailMCPSchema.boolean(),
            "checkable": TrailMCPSchema.boolean(),
            "checked": TrailMCPSchema.boolean(),
            // Only on a `window`: who draws the system surface (a permission dialog, SpringBoard's
            // alert) whose elements follow it.
            "systemOwner": TrailMCPSchema.string(),
            "clippedFields": TrailMCPSchema.array(
                items: TrailMCPSchema.string(enum: PerceptionClippedField.allCases.map(\.rawValue)),
                maximumItems: PerceptionClippedField.allCases.count
            ),
            // Whether a tap reaches it now: past the screen (scroll first) or under something.
            "offscreen": TrailMCPSchema.string(enum: PerceptionOffscreenSide.allCases.map(\.rawValue)),
            "coveredBy": TrailMCPSchema.string(),
        ],
        required: [
            "elementId",
            "stableId",
            "role",
            "platformRole",
            "frameInScreenPoints",
            "enabled",
        ]
    )
}

/// Agent-facing completion/synchronization policy shared by the input and wait tools: only `mode` is required.
struct TrailMCPCompletionPolicyArguments: Decodable, Sendable {
    let mode: SynchronizationMode
    let signal: SynchronizationSignal?
    let applicationID: String?
    let timeoutMilliseconds: UInt64?
    let pollIntervalMilliseconds: UInt64?
    let quietWindowMilliseconds: UInt64?
    let visualDifferenceThresholdPermille: UInt16?

    private enum CodingKeys: String, CodingKey {
        case mode, signal
        case applicationID = "applicationId"
        case timeoutMilliseconds, pollIntervalMilliseconds, quietWindowMilliseconds
        case visualDifferenceThresholdPermille
    }

    func makePolicy() throws -> InputCompletionPolicy {
        try makePolicy(applicationID: applicationID)
    }

    /// Omitted knobs take the TrailClient defaults, exactly as the CLI does.
    func makePolicy(applicationID: String?) throws -> InputCompletionPolicy {
        try InputCompletionPolicy(
            mode: mode,
            signal: signal ?? .semantic,
            applicationID: applicationID,
            timeoutMilliseconds: timeoutMilliseconds
                ?? SynchronizationLimits.defaultTimeoutMilliseconds,
            pollIntervalMilliseconds: pollIntervalMilliseconds
                ?? SynchronizationLimits.defaultPollIntervalMilliseconds,
            quietWindowMilliseconds: quietWindowMilliseconds
                ?? SynchronizationLimits.defaultQuietWindowMilliseconds,
            visualDifferenceThresholdPermille: visualDifferenceThresholdPermille
                ?? SynchronizationLimits.defaultVisualDifferenceThresholdPermille
        )
    }
}
