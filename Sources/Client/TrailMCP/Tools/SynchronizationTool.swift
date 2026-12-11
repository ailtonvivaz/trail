import MCP
import TrailClient

/// The three waits, one MCP tool each: `wait_for_screen_change`, `wait_for_settled` and
/// `wait_for_element`. They share one handler that takes `policy.mode`, which each tool sets.
enum SynchronizationTool {
    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?,
        observations: TrailMCPObservationMemory = TrailMCPObservationMemory()
    ) -> [TrailMCPToolDefinition] {
        let handle = waitHandler(
            client: client,
            environmentDeviceID: environmentDeviceID,
            observations: observations
        )
        return waits.map { wait in
            TrailMCPToolDefinition(
                tool: Tool(
                    name: wait.name,
                    title: wait.title,
                    description: wait.description,
                    inputSchema: wait.inputSchema,
                    annotations: .init(
                        title: wait.title,
                        readOnlyHint: true,
                        destructiveHint: false,
                        idempotentHint: false,
                        openWorldHint: false
                    ),
                    outputSchema: SynchronizationSchema.output
                ),
                handler: { arguments in
                    try await handle(try wait.lift(arguments))
                }
            )
        }
    }

    /// A wait tool: its name says the `mode`, so the agent never fills a policy object.
    private struct Wait: Sendable {
        let name: String
        let title: String
        let mode: SynchronizationMode
        let description: String
        let inputSchema: Value
        /// The flat arguments that belong in `policy`.
        let policyKeys: [String]
        /// The flat arguments that belong in `element` (element wait only).
        let elementKeys: [String]

        func lift(_ arguments: [String: Value]) throws -> [String: Value] {
            for key in ["policy", "element"] where arguments[key] != nil {
                throw TrailMCPArgumentError(message: "Unknown argument: \(key).")
            }
            var rest = arguments
            var policy: [String: Value] = ["mode": .string(mode.rawValue)]
            for key in policyKeys {
                if let value = rest.removeValue(forKey: key) { policy[key] = value }
            }
            var element: [String: Value] = [:]
            for key in elementKeys {
                if let value = rest.removeValue(forKey: key) { element[key] = value }
            }
            rest["policy"] = .object(policy)
            if !element.isEmpty { rest["element"] = .object(element) }
            return rest
        }
    }

    private static var waits: [Wait] {
        [
            Wait(
                name: "wait_for_screen_change",
                title: "Wait for screen change",
                mode: .change,
                description: "Waits for the screen to change from what this server last showed you (a snapshot, an action or a scroll; read the screen first), for a change you did not cause such as a loading finishing. Answers terminal, changed and screen (lines; elements with format full).",
                inputSchema: SynchronizationSchema.input(
                    applicationRequired: false,
                    knobs: ["signal", "timeoutMilliseconds", "pollIntervalMilliseconds", "visualDifferenceThresholdPermille"]
                ),
                policyKeys: ["signal", "timeoutMilliseconds", "pollIntervalMilliseconds", "visualDifferenceThresholdPermille"],
                elementKeys: []
            ),
            Wait(
                name: "wait_for_settled",
                title: "Wait for screen to settle",
                mode: .settled,
                description: "Waits until the screen stays still for the quiet window (already still counts). Use it after an action that animates or loads.",
                inputSchema: SynchronizationSchema.input(
                    applicationRequired: false,
                    knobs: ["signal", "timeoutMilliseconds", "pollIntervalMilliseconds", "quietWindowMilliseconds", "visualDifferenceThresholdPermille"]
                ),
                policyKeys: ["signal", "timeoutMilliseconds", "pollIntervalMilliseconds", "quietWindowMilliseconds", "visualDifferenceThresholdPermille"],
                elementKeys: []
            ),
            Wait(
                name: "wait_for_element",
                title: "Wait for element",
                mode: .element,
                description: "Waits for one element: until appears, disappears, actionable or hasText (with text). Ends satisfied, timedOut (element.state says the last state seen: notFound, offscreen, disabled, moving, covered, textMismatch) or failed (target_ambiguous). Answers terminal, changed and screen.",
                inputSchema: SynchronizationSchema.elementInput,
                policyKeys: ["timeoutMilliseconds", "pollIntervalMilliseconds"],
                elementKeys: ["query", "until", "text"]
            ),
        ]
    }

    /// The one handler every wait ends in: it takes `policy` (with its `mode`) and, for an
    /// element wait, `element`, which `Wait.lift` builds from the tool's flat arguments.
    private static func waitHandler(
        client: any TrailMCPClient,
        environmentDeviceID: String?,
        observations: TrailMCPObservationMemory
    ) -> TrailMCPToolDefinition.Handler {
        { arguments in
            let decoded = try decode(arguments)
            let policy = try decoded.policy.makePolicy(applicationID: decoded.applicationID)
            guard policy.mode != .dispatch else {
                throw TrailMCPArgumentError(
                    message: "An explicit synchronization wait requires change, settled or element mode."
                )
            }

            let deviceID = try client.deviceSelector(
                explicitDeviceID: decoded.deviceID,
                environmentDeviceID: environmentDeviceID
            )
            if policy.mode == .element || decoded.element != nil {
                guard policy.mode == .element, let element = decoded.element else {
                    throw TrailMCPArgumentError(
                        message: "element goes with policy.mode=element, and element mode needs element."
                    )
                }
                guard let applicationID = decoded.applicationID else {
                    throw TrailMCPArgumentError(message: "An element wait requires applicationId.")
                }
                let result = try await client.waitForAgentElement(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    condition: try element.makeCondition(),
                    timeoutMilliseconds: policy.timeoutMilliseconds,
                    pollIntervalMilliseconds: policy.pollIntervalMilliseconds
                )
                await observations.record(result.synchronization, deviceSelector: deviceID)
                let outcome = result.synchronization.element
                return try TrailMCPResult.success(
                    text: "Element wait finished with terminal \(result.synchronization.terminal.rawValue)"
                        + (outcome.map { ", state \($0.state.rawValue)." } ?? "."),
                    output: try structured(result, format: decoded.format)
                )
            }
            // Only `change` reads the memory: `settled` must not wait for a change that
            // already happened, and `element` waits on a condition, not on a change.
            var baseline: TrailMCPObservationMemory.Observation?
            if policy.mode == .change {
                baseline = await observations.lastObservation(
                    deviceID: deviceID,
                    applicationID: decoded.applicationID
                )
                guard baseline != nil else {
                    throw TrailMCPArgumentError(message: noObservationGuidance)
                }
            }
            let result = try await client.waitForAgentSynchronization(
                deviceID: deviceID,
                applicationID: decoded.applicationID,
                policy: policy,
                baseline: baseline?.semantic,
                visualBaseline: baseline?.visual
            )
            await observations.record(result.synchronization, deviceSelector: deviceID)

            return try TrailMCPResult.success(
                text: "Synchronization wait finished with terminal \(result.synchronization.terminal.rawValue).",
                output: try structured(result, format: decoded.format)
            )
        }
    }

    /// What a `change` wait without a stored observation tells the agent.
    static let noObservationGuidance =
        "No screen to wait from yet. Read the screen with snapshot (or act with an input tool such as tap) first, then wait for a change; or use wait_for_settled to wait for the screen to stop moving."

    /// The wait as the `SynchronizationBrief`; its screen follows `format` (compact by default).
    static func structured(
        _ result: SynchronizationWaitResult,
        format: PerceptionFormat?
    ) throws -> Value {
        try TrailMCPResult.isoDated(SynchronizationBrief(result, format: format ?? .compact))
    }

    private struct Arguments: Decodable {
        let deviceID: String?
        let applicationID: String?
        let policy: TrailMCPCompletionPolicyArguments
        let format: PerceptionFormat?
        let element: ElementArguments?

        private enum CodingKeys: String, CodingKey {
            case deviceID = "deviceId"
            case applicationID = "applicationId"
            case policy
            case format
            case element
        }
    }

    private struct ElementArguments: Decodable {
        let query: QueryArguments
        let until: ElementWaitUntil
        let text: String?

        func makeCondition() throws -> ElementWaitCondition {
            try ElementWaitCondition(query: query.makeQuery(), until: until, text: text)
        }
    }

    private struct QueryArguments: Decodable {
        let value: String?
        let accessibilityIdentifier: String?
        let role: PerceptionRole?
        let index: Int?
        let elementId: String?

        func makeQuery() throws -> ElementQuery {
            try ElementQuery(
                value: value,
                accessibilityIdentifier: accessibilityIdentifier,
                role: role,
                index: index,
                elementID: elementId
            )
        }
    }

    private static func decode(_ arguments: [String: Value]) throws -> Arguments {
        try TrailMCPArgumentDecoder.decode(
            Arguments.self,
            from: arguments,
            allowedKeys: [
                "deviceId", "applicationId", "policy", "format", "element",
            ],
            validate: { arguments in
                _ = try TrailMCPArgumentDecoder.object(
                    arguments["policy"],
                    field: "policy",
                    allowedKeys: [
                        "mode",
                        "signal",
                        "timeoutMilliseconds",
                        "pollIntervalMilliseconds",
                        "quietWindowMilliseconds",
                        "visualDifferenceThresholdPermille",
                    ]
                )
                try validateOptionalObject(
                    arguments["element"],
                    field: "element",
                    allowedKeys: ["query", "until", "text"]
                )
                if case let .object(element) = arguments["element"] {
                    _ = try TrailMCPArgumentDecoder.object(
                        element["query"],
                        field: "element.query",
                        allowedKeys: ["value", "accessibilityIdentifier", "role", "index", "elementId"]
                    )
                }
            }
        )
    }

    private static func validateOptionalObject(
        _ value: Value?,
        field: String,
        allowedKeys: Set<String>
    ) throws {
        guard let value else { return }
        _ = try TrailMCPArgumentDecoder.object(
            value,
            field: field,
            allowedKeys: allowedKeys
        )
    }
}

private enum SynchronizationSchema {
    /// The properties of a mode-fixed wait: `knobs` are the policy fields that mode reads.
    static func input(applicationRequired: Bool, knobs: [String]) -> Value {
        var properties = common
        for knob in knobs { properties[knob] = policyKnobs[knob] }
        return TrailMCPSchema.rootObject(
            properties: properties,
            required: applicationRequired ? ["applicationId"] : []
        )
    }

    static let elementInput: Value = {
        var properties = common
        for knob in ["timeoutMilliseconds", "pollIntervalMilliseconds"] {
            properties[knob] = policyKnobs[knob]
        }
        let condition = ElementWaitSchemas.condition
        guard case let .object(fields) = condition, case let .object(conditionProperties)? = fields["properties"]
        else { preconditionFailure("ElementWaitSchemas.condition is an object schema") }
        for (key, value) in conditionProperties { properties[key] = value }
        properties["applicationId"] = TrailMCPSchema.string(
            description: "Foreground application identifier."
        )
        return TrailMCPSchema.rootObject(
            properties: properties,
            required: ["applicationId", "query", "until"]
        )
    }()

    private static let common: [String: Value] = [
        "deviceId": TrailMCPSchema.string(
            description: "Device selector: ID, short reference, exact name or unique platform. Falls back to TRAIL_DEVICE, then automatic selection."
        ),
        "applicationId": TrailMCPSchema.string(
            description: "Foreground application identifier. Required by semantic synchronization."
        ),
        "format": TrailMCPPerceptionFormat.inputSchema,
    ]

    static var output: Value { TrailMCPSchema.asRoot(briefOutput) }

    /// `SynchronizationBrief`: how the wait ended, whether the screen changed, and the screen.
    private static let briefOutput = TrailMCPSchema.object(
        properties: [
            "terminal": TrailMCPSchema.string(enum: SynchronizationTerminal.allCases.map(\.rawValue)),
            "changed": TrailMCPSchema.boolean(),
            "screen": TrailMCPPerceptionFormat.briefScreenSchema,
            "failureCode": TrailMCPSchema.string(
                enum: TrailClientErrorCode.allCases.map(\.rawValue)
            ),
            "element": TrailMCPSchema.object(
                properties: [
                    "state": TrailMCPSchema.string(enum: ElementWaitState.allCases.map(\.rawValue))
                ],
                required: ["state"]
            ),
        ],
        required: ["terminal", "changed"]
    )

    private static let policyKnobs: [String: Value] = [
        "signal": TrailMCPSchema.string(enum: SynchronizationSignal.allCases.map(\.rawValue)),
        "timeoutMilliseconds": boundedInteger(
            minimum: 1,
            maximum: Int(SynchronizationLimits.maximumTimeoutMilliseconds)
        ),
        "pollIntervalMilliseconds": boundedInteger(
            minimum: Int(SynchronizationLimits.minimumPollIntervalMilliseconds),
            maximum: Int(SynchronizationLimits.maximumPollIntervalMilliseconds)
        ),
        "quietWindowMilliseconds": boundedInteger(
            minimum: 1,
            maximum: Int(SynchronizationLimits.maximumQuietWindowMilliseconds)
        ),
        "visualDifferenceThresholdPermille": boundedInteger(
            minimum: 1,
            maximum: Int(SynchronizationLimits.maximumVisualDifferenceThresholdPermille)
        ),
    ]

    private static func boundedInteger(minimum: Int, maximum: Int) -> Value {
        .object([
            "type": "integer",
            "minimum": .int(minimum),
            "maximum": .int(maximum),
        ])
    }
}
