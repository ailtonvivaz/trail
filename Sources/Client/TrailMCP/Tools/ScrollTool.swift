import MCP
import TrailClient

/// `scroll` (J3): scrolls until an element qualifies, or one page. The same daemon
/// operation as `trail scroll`; the daemon owns the algorithm (container, direction, end of
/// list), so an agent never loops swipe + snapshot by hand. The screen it ends on travels in the
/// structure (`terminalSnapshot`, compact lines unless `format` is full), as for the input tools.
enum ScrollTool {
    private static let toolName = "scroll"

    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?,
        observations: TrailMCPObservationMemory = TrailMCPObservationMemory()
    ) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: toolName,
                    title: "Scroll",
                    description: "Scrolls the app until an element qualifies (until: an element query plus appears, actionable (default) or hasText), or one page without until. direction auto follows the target, or goes down and turns back once at the end; up, down, left, right say where the content advances. within names the container (default: the target's scrollable ancestor, else the largest on screen). Answers swipes, direction, reachedEnd, element.state when there is a target, and screen (lines; elements with format full). Failures say swipes and direction: target_not_found (reason end_of_list, max_swipes, text_mismatch), target_not_actionable (reason target_covered, target_not_hittable), target_ambiguous, scroll_container_not_found, timeout. Use this instead of swipe plus snapshot loops; to act on the element after, use tap (or another input tool) with scrollIntoView.",
                    inputSchema: inputSchema,
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Scroll",
                        destructive: false,
                        idempotent: false
                    ),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let decoded = try decode(TrailMCPToolSupport.textQueries(arguments))
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )
                    let result = try await client.scrollAgent(
                        deviceID: deviceID,
                        request: try decoded.makeRequest()
                    )
                    if let terminal = result.terminalSnapshot {
                        await observations.record(terminal, deviceSelector: deviceID)
                    }
                    return try TrailMCPResult.success(
                        text: summary(result),
                        output: try structured(result, format: decoded.format ?? .compact)
                    )
                }
            ),
        ]
    }

    /// The result as the `ScrollBrief` in `format`.
    static func structured(_ result: ScrollResult, format: PerceptionFormat) throws -> Value {
        try TrailMCPResult.isoDated(ScrollBrief(result, format: format))
    }

    /// One line: what the scroll did and where the target ended.
    static func summary(_ result: ScrollResult) -> String {
        let outcome = result.scroll
        var text = "Scrolled \(outcome.swipes) swipe\(outcome.swipes == 1 ? "" : "s") \(outcome.direction.rawValue)"
        if outcome.reachedEnd { text += ", end of the container" }
        if let element = result.element {
            text += "; element \(element.state.rawValue)"
            if element.satisfied { text += " (satisfied)" }
        }
        return text + "."
    }

    // MARK: Arguments

    static let allowedKeys: Set<String> = [
        "deviceId", "applicationId", "until", "direction", "within", "maxSwipes", "timeoutMs", "format",
        "expectScreenReader",
    ]

    struct Arguments: Decodable, Sendable {
        let deviceID: String?
        let applicationID: String?
        let until: UntilArguments?
        let direction: ScrollDirection?
        let within: QueryArguments?
        let maxSwipes: Int?
        let timeoutMs: Int?
        let format: PerceptionFormat?
        let expectScreenReader: ScreenReaderExpectation?

        private enum CodingKeys: String, CodingKey {
            case deviceID = "deviceId"
            case applicationID = "applicationId"
            case until, direction, within, maxSwipes, timeoutMs, format, expectScreenReader
        }

        func makeRequest() throws -> ScrollRequest {
            guard timeoutMs.map({ $0 >= 1 }) ?? true else {
                throw TrailMCPArgumentError(message: "timeoutMs must be at least 1.")
            }
            return try ScrollRequest(
                applicationID: applicationID,
                until: until?.makeCondition(),
                direction: direction ?? .auto,
                within: within?.makeQuery(),
                maxSwipes: maxSwipes ?? ScrollLimits.defaultMaxSwipes,
                timeoutMilliseconds: timeoutMs.map { UInt64($0) } ?? ScrollLimits.defaultTimeoutMilliseconds,
                expectScreenReader: expectScreenReader
            )
        }
    }

    /// The element wait's condition with `until` optional: a target to scroll to is `actionable`
    /// unless said otherwise.
    struct UntilArguments: Decodable, Sendable {
        let query: QueryArguments
        let until: ElementWaitUntil?
        let text: String?

        func makeCondition() throws -> ElementWaitCondition {
            try ElementWaitCondition(
                query: query.makeQuery(),
                until: until ?? (text == nil ? .actionable : .hasText),
                text: text
            )
        }
    }

    struct QueryArguments: Decodable, Sendable {
        let value: String?
        let label: String?
        let accessibilityIdentifier: String?
        let role: PerceptionRole?
        let index: Int?
        let elementId: String?

        func makeQuery() throws -> ElementQuery {
            try ElementQuery(
                value: value,
                label: label,
                accessibilityIdentifier: accessibilityIdentifier,
                role: role,
                index: index,
                elementID: elementId
            )
        }
    }

    private static let queryKeys: Set<String> = ["value", "label", "accessibilityIdentifier", "role", "index", "elementId"]

    private static func decode(_ arguments: [String: Value]) throws -> Arguments {
        try TrailMCPArgumentDecoder.decode(
            Arguments.self,
            from: arguments,
            allowedKeys: allowedKeys,
            validate: { arguments in
                if let until = arguments["until"] {
                    let object = try TrailMCPArgumentDecoder.object(
                        until,
                        field: "until",
                        allowedKeys: ["query", "until", "text"]
                    )
                    _ = try TrailMCPArgumentDecoder.object(
                        object["query"],
                        field: "until.query",
                        allowedKeys: queryKeys
                    )
                }
                if let within = arguments["within"] {
                    _ = try TrailMCPArgumentDecoder.object(
                        within,
                        field: "within",
                        allowedKeys: queryKeys
                    )
                }
            }
        )
    }

    // MARK: Schemas

    private static var untilSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "query": InputTool.sharedElementQuerySchema,
                "until": TrailMCPSchema.string(
                    description: "appears: on screen. actionable (default): on screen, enabled, not moving, nothing on top. hasText: on screen with value/label/title equal to text.",
                    enum: ElementWaitUntil.allCases.filter { $0 != .disappears }.map(\.rawValue)
                ),
                "text": TrailMCPSchema.string(description: "Only with until=hasText."),
            ],
            required: ["query"]
        )
    }

    private static var inputSchema: Value {
        TrailMCPSchema.rootObject(
            properties: TrailMCPToolSupport.inputProperties([
                "applicationId": TrailMCPSchema.string(
                    description: "Scroll the selected app in focus or the focused app."
                ),
                "until": untilSchema,
                "direction": TrailMCPSchema.string(
                    description: "Where the content advances: down reveals what is below. auto (default) follows the target.",
                    enum: ScrollDirection.allCases.map(\.rawValue)
                ),
                "within": InputTool.sharedElementQuerySchema,
                "maxSwipes": TrailMCPSchema.integer(minimum: 1, maximum: ScrollLimits.maximumSwipes),
                "expectScreenReader": TrailMCPSchema.string(enum: ["on", "off"]),
                "timeoutMs": TrailMCPSchema.integer(
                    minimum: 1,
                    maximum: Int(SynchronizationLimits.maximumTimeoutMilliseconds)
                ),
                "format": TrailMCPPerceptionFormat.inputSchema,
            ]),
            required: []
        )
    }

    private static var outputSchema: Value { TrailMCPSchema.asRoot(briefOutputSchema) }

    /// `ScrollBrief`: the movement, the target's state when there is one, and the screen.
    static var briefOutputSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "swipes": TrailMCPSchema.integer(minimum: 0),
                "direction": TrailMCPSchema.string(enum: ScrollDirection.allCases.map(\.rawValue)),
                "reachedEnd": TrailMCPSchema.boolean(),
                "element": TrailMCPSchema.object(
                    properties: [
                        "state": TrailMCPSchema.string(enum: ElementWaitState.allCases.map(\.rawValue))
                    ],
                    required: ["state"]
                ),
                "screen": TrailMCPPerceptionFormat.briefScreenSchema,
            ],
            required: ["swipes", "direction", "reachedEnd"]
        )
    }
}
