import MCP
import TrailClient

/// The input verbs, one MCP tool each (`tap`, `fill`, `go_home`, ...).
enum InputTool {
    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?,
        observations: TrailMCPObservationMemory = TrailMCPObservationMemory()
    ) -> [TrailMCPToolDefinition] {
        let perform = performHandler(
            client: client,
            environmentDeviceID: environmentDeviceID,
            observations: observations
        )
        return verbs.map { verb in
            TrailMCPToolDefinition(
                tool: Tool(
                    name: verb.name,
                    title: verb.title,
                    description: verb.description,
                    inputSchema: inputSchema(for: verb),
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: verb.title,
                        destructive: false,
                        idempotent: false
                    ),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    try await perform(try verb.lift(TrailMCPToolSupport.textQueries(arguments)))
                }
            )
        }
    }

    /// The one handler every verb ends in: it takes `action` (`scope`, `kind` and the verb's
    /// fields), which `Verb.lift` builds from the tool's flat arguments.
    private static func performHandler(
        client: any TrailMCPClient,
        environmentDeviceID: String?,
        observations: TrailMCPObservationMemory
    ) -> TrailMCPToolDefinition.Handler {
        { arguments in
            let decoded = try TrailMCPArgumentDecoder.decode(
                InputArguments.self,
                from: arguments,
                allowedKeys: [
                    "deviceId", "actionId", "action", "completion", "format", "scrollIntoView",
                    "expectScreenReader",
                ],
                validate: validateNestedArguments
            )
            let action = try decoded.action.makeAction()
            let completion = try decoded.completion?.makePolicy() ?? .dispatch
            let deviceID = try client.deviceSelector(
                explicitDeviceID: decoded.deviceID,
                environmentDeviceID: environmentDeviceID
            )
            let receipt = try await client.performAgentInput(
                deviceID: deviceID,
                action: action,
                actionID: decoded.actionID,
                completion: completion,
                scrollIntoView: decoded.scrollIntoView ?? false,
                expectScreenReader: decoded.expectScreenReader
            )
            if let synchronization = receipt.synchronization {
                await observations.record(synchronization, deviceSelector: deviceID)
            }
            return try TrailMCPResult.success(
                text: Self.summary(receipt),
                output: TrailMCPPerceptionFormat.structured(
                    receipt,
                    format: decoded.format ?? .compact
                )
            )
        }
    }

    /// What a verb tool is: its name says the `kind`, and its arguments say the `scope` (a
    /// `point` is the screen, a `query` an element), so the agent fills neither.
    struct Verb: Sendable {
        enum Scope: Sendable {
            /// A point or a query, exactly one.
            case either
            /// Only the screen.
            case physical
            /// Only an element.
            case element
            /// The focused field, or an element when a query is given.
            case elementOptional
        }

        let name: String
        let title: String
        /// The legacy `action.kind` the handler understands.
        let kind: String
        let scope: Scope
        let description: String
        var fields: [String: Value] = [:]
        var required: [String] = []
        /// The tool's flat arguments that belong inside `action`.
        let actionKeys: [String]

        var targetKeys: [String] { ["point", "query"] }

        func lift(_ arguments: [String: Value]) throws -> [String: Value] {
            // `action` is built here from the flat keys; a client-supplied one would be overwritten.
            if arguments["action"] != nil {
                throw TrailMCPArgumentError(message: "Unknown argument: action.")
            }
            var rest = arguments
            var action: [String: Value] = [:]
            for key in actionKeys {
                if let value = rest.removeValue(forKey: key) { action[key] = value }
            }
            let elementScope: Bool
            switch scope {
            case .physical:
                elementScope = false
            case .element:
                elementScope = true
            case .either:
                let hasPoint = action["point"] != nil
                let hasQuery = action["query"] != nil
                guard hasPoint != hasQuery else {
                    throw TrailMCPArgumentError(message: "\(name) takes either point or query.")
                }
                elementScope = hasQuery
            case .elementOptional:
                elementScope = action["query"] != nil
            }
            if !elementScope, action["application"] != nil {
                throw TrailMCPArgumentError(message: "application goes with query.")
            }
            action["scope"] = .string(elementScope ? "element" : "physical")
            action["kind"] = .string(kind)
            rest["action"] = .object(action)
            return rest
        }
    }
}

private extension InputTool {
    /// One line: what happened and, when the completion read the screen, its summary (the screen
    /// itself travels in the structure only).
    static func summary(_ receipt: ActionReceipt) -> String {
        var text = "\(receipt.kind.rawValue) \(receipt.outcome.rawValue)"
        if let synchronization = receipt.synchronization {
            text += ", \(synchronization.terminal.rawValue)"
        }
        if let terminal = receipt.synchronization?.terminalSnapshot {
            text += " · " + TrailMCPPerceptionFormat.summary(terminal)
        }
        if let notice = receipt.screenReader?.touchBypassNotice(driveWith: "perform_screen_reader_action") {
            text += "\n" + notice
        }
        return text
    }

    struct InputArguments: Decodable, Sendable {
        let deviceID: String?
        let actionID: String?
        let action: ActionArguments
        let completion: TrailMCPCompletionPolicyArguments?
        /// How `synchronization.terminalSnapshot` is shaped (J7); `compact` when omitted.
        let format: PerceptionFormat?
        /// Element actions only: scroll until the element is actionable, then act (J3). Never implied.
        let scrollIntoView: Bool?
        /// Fails with `screen_reader_state_mismatch`, before anything runs, when the reader differs.
        let expectScreenReader: ScreenReaderExpectation?

        private enum CodingKeys: String, CodingKey {
            case deviceID = "deviceId"
            case actionID = "actionId"
            case action, completion, format, scrollIntoView, expectScreenReader
        }

    }

    struct PointArguments: Decodable, Sendable {
        let x: Double
        let y: Double

        func makePoint() throws -> NormalizedPoint {
            try NormalizedPoint(x: x, y: y)
        }
    }

    /// The MCP's action vocabulary: every receipt kind, plus `clear`, which is a `fill` with no
    /// text and comes back as a `fill` receipt.
    enum KindArgument: Decodable, Sendable, Equatable {
        case action(InputActionKind)
        case clear

        static let clearName = "clear"

        init(name: String) throws {
            if name == Self.clearName {
                self = .clear
            } else if let kind = InputActionKind(rawValue: name) {
                self = .action(kind)
            } else {
                throw TrailMCPArgumentError(message: "Unknown input kind '\(name)'.")
            }
        }

        init(from decoder: any Decoder) throws {
            try self.init(name: decoder.singleValueContainer().decode(String.self))
        }
    }

    struct ActionArguments: Decodable, Sendable {
        let scope: InputScope
        let kind: KindArgument
        let application: ApplicationArguments?
        let query: QueryArguments?
        let point: PointArguments?
        let from: PointArguments?
        let to: PointArguments?
        let durationMilliseconds: UInt64?
        let holdDurationMilliseconds: UInt64?
        let moveDurationMilliseconds: UInt64?
        let text: String?
        let key: InputKey?
        let modifiers: [InputKeyModifier]?
        let bestEffort: Bool?
        let button: HardwareButton?
        let holdMilliseconds: UInt64?
        let scale: Double?
        let degrees: Double?
        let fingers: Int?

        private enum CodingKeys: String, CodingKey {
            case scope, kind
            case application, query, point, from, to
            case durationMilliseconds, holdDurationMilliseconds, moveDurationMilliseconds
            case text, key, modifiers, bestEffort
            case button, holdMilliseconds
            case scale, degrees, fingers
        }

        /// The finger count when more than one finger is asked for; nil for the plain single-finger
        /// action. A count outside 1...5 is refused here, before the client validates the gesture.
        private func extraFingers() throws -> Int? {
            guard let fingers else { return nil }
            guard (1 ... MultiTouchGesture.maximumFingers).contains(fingers) else {
                throw TrailMCPArgumentError(
                    message: "fingers must be within 1...\(MultiTouchGesture.maximumFingers)."
                )
            }
            return fingers >= 2 ? fingers : nil
        }

        func makeAction() throws -> InputAction {
            switch (scope, kind) {
            case (.physical, .action(.tap)):
                let tapPoint = try required(point, field: "action.point").makePoint()
                if let fingers = try extraFingers() {
                    return .physical(.multiTouch(.tap(point: tapPoint, fingers: fingers)))
                }
                return .physical(.tap(point: tapPoint))
            case (.physical, .action(.doubleTap)):
                return .physical(.doubleTap(
                    point: try required(point, field: "action.point").makePoint()
                ))
            case (.physical, .action(.longPress)):
                return .physical(.longPress(
                    point: try required(point, field: "action.point").makePoint(),
                    duration: try duration(durationMilliseconds ?? InputDefaults.longPressMilliseconds, field: "action.durationMilliseconds")
                ))
            case (.physical, .action(.swipe)):
                let start = try required(from, field: "action.from").makePoint()
                let end = try required(to, field: "action.to").makePoint()
                let swipeDuration = try duration(
                    durationMilliseconds ?? InputDefaults.swipeMilliseconds,
                    field: "action.durationMilliseconds"
                )
                if let fingers = try extraFingers() {
                    return .physical(.multiTouch(.swipe(
                        from: start, to: end, fingers: fingers, duration: swipeDuration
                    )))
                }
                return .physical(.swipe(from: start, to: end, duration: swipeDuration))
            case (.physical, .action(.pinch)):
                return .physical(.multiTouch(.pinch(
                    center: try required(point, field: "action.point").makePoint(),
                    scale: scale ?? 1,
                    degrees: degrees ?? 0,
                    fingers: fingers ?? 2,
                    duration: try pinchDuration()
                )))
            case (.physical, .action(.drag)):
                return .physical(.drag(
                    from: try required(from, field: "action.from").makePoint(),
                    to: try required(to, field: "action.to").makePoint(),
                    holdDuration: try duration(
                        holdDurationMilliseconds ?? InputDefaults.dragHoldMilliseconds,
                        field: "action.holdDurationMilliseconds"
                    ),
                    moveDuration: try duration(
                        moveDurationMilliseconds ?? InputDefaults.dragMoveMilliseconds,
                        field: "action.moveDurationMilliseconds"
                    )
                ))
            case (.physical, .action(.type)):
                return .physical(.typeFocused(
                    text: try required(text, field: "action.text")
                ))
            case (.physical, .action(.pressKey)):
                return .physical(.pressKey(
                    try required(key, field: "action.key"),
                    modifiers: Set(modifiers ?? [])
                ))
            case (.physical, .action(.home)):
                return .physical(.home)
            case (.physical, .action(.back)):
                return .physical(.back(bestEffort: bestEffort ?? false))
            case (.physical, .action(.appSwitcher)):
                return .physical(.appSwitcher)
            case (.physical, .action(.shake)):
                return .physical(.shake)
            case (.physical, .action(.pressButton)):
                return .physical(.pressButton(
                    try required(button, field: "action.button"),
                    hold: try duration(holdMilliseconds ?? InputDefaults.buttonHoldMilliseconds, field: "action.holdMilliseconds")
                ))
            case (.element, .action(.tap)):
                if let fingers = try extraFingers() {
                    return .element(.multiTouch(
                        application: try application?.makeTarget() ?? .foreground,
                        query: try required(query, field: "action.query").makeQuery(),
                        gesture: .tap(fingers: fingers)
                    ))
                }
                return .element(.tap(
                    application: try application?.makeTarget() ?? .foreground,
                    query: try required(query, field: "action.query").makeQuery()
                ))
            case (.element, .action(.pinch)):
                return .element(.multiTouch(
                    application: try application?.makeTarget() ?? .foreground,
                    query: try required(query, field: "action.query").makeQuery(),
                    gesture: .pinch(
                        scale: scale ?? 1,
                        degrees: degrees ?? 0,
                        fingers: fingers ?? 2,
                        duration: try pinchDuration()
                    )
                ))
            case (.element, .action(.doubleTap)):
                return .element(.doubleTap(
                    application: try application?.makeTarget() ?? .foreground,
                    query: try required(query, field: "action.query").makeQuery()
                ))
            case (.element, .action(.longPress)):
                return .element(.longPress(
                    application: try application?.makeTarget() ?? .foreground,
                    query: try required(query, field: "action.query").makeQuery(),
                    duration: try duration(durationMilliseconds ?? InputDefaults.longPressMilliseconds, field: "action.durationMilliseconds")
                ))
            case (.element, .action(.type)):
                return .element(.type(
                    application: try application?.makeTarget() ?? .foreground,
                    query: try required(query, field: "action.query").makeQuery(),
                    text: try required(text, field: "action.text")
                ))
            case (.element, .action(.fill)):
                // An absent text is the clear, said with `kind: clear` or `text: ""` as well.
                return .element(.fill(
                    application: try application?.makeTarget() ?? .foreground,
                    query: try required(query, field: "action.query").makeQuery(),
                    text: text ?? ""
                ))
            case (.element, .clear):
                return .element(.fill(
                    application: try application?.makeTarget() ?? .foreground,
                    query: try required(query, field: "action.query").makeQuery(),
                    text: ""
                ))
            default:
                throw TrailMCPArgumentError(
                    message: "Unsupported input scope and kind combination."
                )
            }
        }

        private func pinchDuration() throws -> InputDuration {
            try duration(
                durationMilliseconds ?? InputDefaults.swipeMilliseconds,
                field: "action.durationMilliseconds"
            )
        }

        private func duration(_ value: UInt64, field: String) throws -> InputDuration {
            try InputDuration(milliseconds: value)
        }

        private func required<Value>(_ value: Value?, field: String) throws -> Value {
            guard let value else {
                throw TrailMCPArgumentError(message: "Missing required argument: \(field).")
            }
            return value
        }
    }

    struct ApplicationArguments: Decodable, Sendable {
        enum Kind: String, Decodable, Sendable {
            case foreground
            case identifier
        }

        let kind: Kind
        let identifier: String?

        func makeTarget() throws -> ApplicationTarget {
            switch kind {
            case .foreground:
                guard identifier == nil else {
                    throw TrailMCPArgumentError(
                        message: "Foreground application target cannot include an identifier."
                    )
                }
                return .foreground
            case .identifier:
                guard let identifier else {
                    throw TrailMCPArgumentError(
                        message: "Identifier application target requires an identifier."
                    )
                }
                return try ApplicationTarget(identifier: identifier)
            }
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

    static func validateNestedArguments(_ arguments: [String: Value]) throws {
        let action = try TrailMCPArgumentDecoder.object(
            arguments["action"],
            field: "action",
            allowedKeys: actionKeys(for: arguments["action"])
        )

        for field in ["point", "from", "to"] where action[field] != nil {
            _ = try TrailMCPArgumentDecoder.object(
                action[field],
                field: "action.\(field)",
                allowedKeys: ["x", "y"]
            )
        }
        if action["application"] != nil {
            _ = try TrailMCPArgumentDecoder.object(
                action["application"],
                field: "action.application",
                allowedKeys: ["kind", "identifier"]
            )
        }
        if action["query"] != nil {
            _ = try TrailMCPArgumentDecoder.object(
                action["query"],
                field: "action.query",
                allowedKeys: ["value", "label", "accessibilityIdentifier", "role", "index", "elementId"]
            )
        }
        if arguments["completion"] != nil {
            _ = try TrailMCPArgumentDecoder.object(
                arguments["completion"],
                field: "completion",
                allowedKeys: [
                    "mode", "signal", "applicationId", "timeoutMilliseconds",
                    "pollIntervalMilliseconds", "quietWindowMilliseconds",
                    "visualDifferenceThresholdPermille",
                ]
            )
        }
    }

    static func actionKeys(for value: Value?) throws -> Set<String> {
        guard case let .object(action) = value,
              case let .string(scopeValue) = action["scope"],
              case let .string(kindValue) = action["kind"],
              let scope = InputScope(rawValue: scopeValue),
              let kind = try? KindArgument(name: kindValue)
        else {
            throw TrailMCPArgumentError(message: "Input action requires valid scope and kind discriminators.")
        }

        let discriminators: Set<String> = ["scope", "kind"]
        return switch (scope, kind) {
        case (.physical, .action(.tap)):
            discriminators.union(["point", "fingers"])
        case (.physical, .action(.doubleTap)):
            discriminators.union(["point"])
        case (.physical, .action(.longPress)):
            discriminators.union(["point", "durationMilliseconds"])
        case (.physical, .action(.swipe)):
            discriminators.union(["from", "to", "durationMilliseconds", "fingers"])
        case (.physical, .action(.pinch)):
            discriminators.union(["point", "scale", "degrees", "fingers", "durationMilliseconds"])
        case (.physical, .action(.drag)):
            discriminators.union([
                "from", "to", "holdDurationMilliseconds", "moveDurationMilliseconds",
            ])
        case (.physical, .action(.type)):
            discriminators.union(["text"])
        case (.physical, .action(.pressKey)):
            discriminators.union(["key", "modifiers"])
        case (.physical, .action(.home)), (.physical, .action(.appSwitcher)), (.physical, .action(.shake)):
            discriminators
        case (.physical, .action(.back)):
            discriminators.union(["bestEffort"])
        case (.physical, .action(.pressButton)):
            discriminators.union(["button", "holdMilliseconds"])
        case (.element, .action(.tap)):
            discriminators.union(["application", "query", "fingers"])
        case (.element, .action(.pinch)):
            discriminators.union(["application", "query", "scale", "degrees", "fingers", "durationMilliseconds"])
        case (.element, .action(.doubleTap)):
            discriminators.union(["application", "query"])
        case (.element, .action(.longPress)):
            discriminators.union(["application", "query", "durationMilliseconds"])
        case (.element, .action(.type)), (.element, .action(.fill)):
            discriminators.union(["application", "query", "text"])
        case (.element, .clear):
            discriminators.union(["application", "query"])
        default:
            throw TrailMCPArgumentError(message: "Unsupported input scope and kind combination.")
        }
    }
}

private extension InputTool {
    /// The properties every verb shares, built once per tool: the target device, the completion
    /// policy, the receipt format and the reader guard.
    static func sharedProperties(elementCapable: Bool) -> [String: Value] {
        var properties: [String: Value] = [
            "deviceId": TrailMCPSchema.string(
                description: "Optional device selector: ID, short reference, exact name or unique platform. Falls back to TRAIL_DEVICE or automatic selection."
            ),
            "actionId": TrailMCPSchema.string(
                description: "Optional canonical lowercase UUID used for action identity."
            ),
            "completion": completionSchema,
            "format": TrailMCPPerceptionFormat.inputSchema,
            "expectScreenReader": TrailMCPSchema.string(
                description: "Fail with screen_reader_state_mismatch, nothing run, unless the reader is on/off.",
                enum: ["on", "off"]
            ),
        ]
        if elementCapable {
            properties["scrollIntoView"] = TrailMCPSchema.boolean(
                description: "With query: first scroll until the element is actionable (like scroll with direction auto), then act. Default false."
            )
        }
        return properties
    }

    static func inputSchema(for verb: Verb) -> Value {
        var fields = verb.fields
        fields.merge(
            sharedProperties(elementCapable: verb.scope != .physical),
            uniquingKeysWith: { verbField, _ in verbField }
        )
        guard case var .object(schema) = TrailMCPSchema.rootObject(
            properties: fields,
            required: verb.required
        ) else {
            preconditionFailure("TrailMCPSchema.rootObject must produce an object")
        }
        if verb.scope == .either {
            // Exactly one target: a point (the screen) or a query (an element).
            schema["oneOf"] = .array(
                verb.targetKeys.map { .object(["required": .array([.string($0)])]) }
            )
        }
        return .object(schema)
    }

    static let pointFields: [String: Value] = ["point": pointSchema]
    static var elementFields: [String: Value] {
        ["application": applicationTargetSchema, "query": elementQuerySchema]
    }

    static let fingersTapDescription =
        "Fingers down together like a hand, 1...5 (default 1); with query, around the element's center."
    static let fingersSwipeDescription =
        "Fingers moving together like a hand, 1...5 (default 1)."
    static let fingersCircleDescription =
        "Fingers of the hand that spreads, closes or turns, 2...5 (default 2)."

    static func fingersSchema(minimum: Int, description: String) -> Value {
        .object([
            "type": "integer",
            "minimum": .int(minimum),
            "maximum": .int(MultiTouchGesture.maximumFingers),
            "description": .string(description),
        ])
    }

    /// The 16 verbs, in the order the catalog lists them.
    static var verbs: [Verb] {
        [
            Verb(
                name: "tap", title: "Tap", kind: "tap", scope: .either,
                description: "Taps a screen point (point, normalized 0..1) or an element (query). Stop at the lock screen. fingers 2...5 taps with that many fingers side by side at once (a two-finger tap), around the point or the element's center. Answers changed, terminal and screen (lines; elements with format full).",
                fields: pointFields.merging(elementFields) { $1 }
                    .merging(["fingers": fingersSchema(minimum: 1, description: fingersTapDescription)]) { $1 },
                actionKeys: ["point", "application", "query", "fingers"]
            ),
            Verb(
                name: "double_tap", title: "Double tap", kind: "doubleTap", scope: .either,
                description: "Double-taps a screen point (point) or an element (query).",
                fields: pointFields.merging(elementFields) { $1 },
                actionKeys: ["point", "application", "query"]
            ),
            Verb(
                name: "long_press", title: "Long press", kind: "longPress", scope: .either,
                description: "Presses and holds a screen point (point) or an element (query).",
                fields: pointFields.merging(elementFields) { $1 }
                    .merging(["durationMilliseconds": durationSchema(minimum: 250)]) { $1 },
                actionKeys: ["point", "application", "query", "durationMilliseconds"]
            ),
            Verb(
                name: "swipe", title: "Swipe", kind: "swipe", scope: .physical,
                description: "Swipes from one screen point to another. fingers 2...5 swipes with that many fingers side by side (a three-finger swipe). To bring an element into view use scroll.",
                fields: [
                    "from": pointSchema, "to": pointSchema,
                    "durationMilliseconds": durationSchema(minimum: 50),
                    "fingers": fingersSchema(minimum: 1, description: fingersSwipeDescription),
                ],
                required: ["from", "to"],
                actionKeys: ["from", "to", "durationMilliseconds", "fingers"]
            ),
            Verb(
                name: "drag", title: "Drag", kind: "drag", scope: .physical,
                description: "Presses at one screen point, holds, and drags to another (reordering, sliders).",
                fields: [
                    "from": pointSchema, "to": pointSchema,
                    "holdDurationMilliseconds": durationSchema(),
                    "moveDurationMilliseconds": durationSchema(minimum: 50),
                ],
                required: ["from", "to"],
                actionKeys: ["from", "to", "holdDurationMilliseconds", "moveDurationMilliseconds"]
            ),
            Verb(
                name: "pinch", title: "Pinch", kind: "pinch", scope: .either,
                description: "Fingers around a point (point) or an element's center (query): pinch, spread or rotate, e.g. zoom a map or photo. scale above 1 spreads (zoom in), below 1 pinches (zoom out), within 0.1...10; degrees turns the fingers (positive clockwise, -720...720); both can combine, and at least one must change. Fingers that would leave the screen fail with invalid_argument: move the point or use a scale nearer 1. rotate_device is the device orientation.",
                fields: pointFields.merging(elementFields) { $1 }
                    .merging([
                        "scale": TrailMCPSchema.number(minimum: 0.1, maximum: 10),
                        "degrees": TrailMCPSchema.number(minimum: -720, maximum: 720),
                        "fingers": fingersSchema(minimum: 2, description: fingersCircleDescription),
                        "durationMilliseconds": durationSchema(minimum: 50),
                    ]) { $1 },
                actionKeys: ["point", "application", "query", "scale", "degrees", "fingers", "durationMilliseconds"]
            ),
            Verb(
                name: "type_text", title: "Type text", kind: "type", scope: .elementOptional,
                description: "Types text, appending: into the focused field, or into the element named by query (it taps it first). Leave device credentials to the owner. To replace a value use fill.",
                fields: elementFields.merging(["text": TrailMCPSchema.string()]) { $1 },
                required: ["text"],
                actionKeys: ["application", "query", "text"]
            ),
            Verb(
                name: "fill", title: "Fill field", kind: "fill", scope: .element,
                description: "Replaces a field's value (type_text appends) and reads it back: fill.outcome, attempts 2 = refilled once after a wrong read-back. fill_verification_failed: the field is wrong, read the screen before retrying.",
                fields: elementFields.merging(["text": TrailMCPSchema.string()]) { $1 },
                required: ["query", "text"],
                actionKeys: ["application", "query", "text"]
            ),
            Verb(
                name: "clear_text", title: "Clear field", kind: "clear", scope: .element,
                description: "Empties a field (a fill with no text) and reads it back.",
                fields: elementFields,
                required: ["query"],
                actionKeys: ["application", "query"]
            ),
            Verb(
                name: "press_key", title: "Press key", kind: "pressKey", scope: .physical,
                description: "Presses a keyboard key on the device, optionally with modifiers held (Shift+Enter: key return, modifiers [shift]). A device that cannot press a modifier refuses with input_unsupported.",
                fields: [
                    "key": TrailMCPSchema.string(enum: InputKey.allCases.map(\.rawValue)),
                    "modifiers": TrailMCPSchema.array(
                        items: TrailMCPSchema.string(enum: InputKeyModifier.allCases.map(\.rawValue)),
                        maximumItems: InputKeyModifier.allCases.count,
                        description: "Modifiers held around the key. Omit for the bare key."
                    ),
                ],
                required: ["key"],
                actionKeys: ["key", "modifiers"]
            ),
            Verb(
                name: "press_button", title: "Press hardware button", kind: "pressButton", scope: .physical,
                description: "Presses a hardware button the device has, optionally holding it.",
                fields: [
                    "button": TrailMCPSchema.string(enum: HardwareButton.allCases.map(\.rawValue)),
                    "holdMilliseconds": durationSchema(),
                ],
                required: ["button"],
                actionKeys: ["button", "holdMilliseconds"]
            ),
            Verb(
                name: "go_home", title: "Go home", kind: "home", scope: .physical,
                description: "Goes to the home screen.",
                actionKeys: []
            ),
            Verb(
                name: "go_back", title: "Go back", kind: "back", scope: .physical,
                description: "Presses Android Back. iOS has no system Back (input_unsupported) unless bestEffort is true: it swipes in from the left edge and fails when the screen did not change.",
                fields: ["bestEffort": TrailMCPSchema.boolean()],
                actionKeys: ["bestEffort"]
            ),
            Verb(
                name: "open_app_switcher", title: "Open app switcher", kind: "appSwitcher", scope: .physical,
                description: "Opens the app switcher.",
                actionKeys: []
            ),
            Verb(
                name: "shake", title: "Shake", kind: "shake", scope: .physical,
                description: "Shakes the device.",
                actionKeys: []
            ),
        ]
    }
    static var pointSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "x": TrailMCPSchema.number(minimum: 0, maximum: 1),
                "y": TrailMCPSchema.number(minimum: 0, maximum: 1),
            ],
            required: ["x", "y"]
        )
    }

    static func durationSchema(minimum: Int = 0) -> Value {
        .object([
            "type": "integer",
            "minimum": .int(minimum),
            "maximum": .int(Int(InputLimits.maximumDurationMilliseconds)),
        ])
    }

    static var applicationTargetSchema: Value {
        .object([
            "oneOf": .array([
                TrailMCPSchema.object(
                    properties: ["kind": constant("foreground")],
                    required: ["kind"]
                ),
                TrailMCPSchema.object(
                    properties: [
                        "kind": constant("identifier"),
                        "identifier": TrailMCPSchema.string(),
                    ],
                    required: ["kind", "identifier"]
                ),
            ])
        ])
    }

    static var elementQuerySchema: Value {
        guard case var .object(schema) = TrailMCPSchema.object(properties: [
            "value": TrailMCPSchema.string(),
            "label": TrailMCPSchema.string(),
            "accessibilityIdentifier": TrailMCPSchema.string(),
            "role": TrailMCPSchema.string(enum: PerceptionRole.allCases.map(\.rawValue)),
            "index": TrailMCPSchema.integer(minimum: 0),
            "elementId": TrailMCPSchema.string(),
        ]) else {
            preconditionFailure("TrailMCPSchema.object must produce an object")
        }
        schema["anyOf"] = .array(
            ["value", "label", "accessibilityIdentifier", "role", "elementId"].map {
                .object(["required": .array([.string($0)])])
            }
        )
        // Text reads like the CLI's argument: @e3 from the last screen, or the element's text.
        return .object(["anyOf": .array([.object(["type": "string", "minLength": 1]), .object(schema)])])
    }

    static var completionSchema: Value {
        TrailMCPSchema.object(
            properties: [
                // `element` is for wait_for_element only; an input refuses it.
                "mode": TrailMCPSchema.string(
                    enum: SynchronizationMode.allCases.filter { $0 != .element }.map(\.rawValue)
                ),
                "signal": TrailMCPSchema.string(enum: SynchronizationSignal.allCases.map(\.rawValue)),
                "applicationId": TrailMCPSchema.string(),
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
            ],
            required: ["mode"]
        )
    }

    static var outputSchema: Value { TrailMCPSchema.asRoot(briefOutputSchema) }

    /// `ActionBrief`: the verdict, and with a wait whether the screen changed, how it ended and
    /// the screen after.
    static var briefOutputSchema: Value {
        TrailMCPSchema.object(
            properties: [
                "outcome": TrailMCPSchema.string(enum: InputOutcome.allCases.map(\.rawValue)),
                "changed": TrailMCPSchema.boolean(),
                "terminal": TrailMCPSchema.string(enum: SynchronizationTerminal.allCases.map(\.rawValue)),
                "failureCode": TrailMCPSchema.string(),
                "screen": TrailMCPPerceptionFormat.briefScreenSchema,
                "matchedBy": TrailMCPSchema.string(enum: ElementMatchKind.allCases.map(\.rawValue)),
                "fill": TrailMCPSchema.object(
                    properties: [
                        "outcome": TrailMCPSchema.string(
                            enum: FillVerificationOutcome.allCases.map(\.rawValue)
                        ),
                        "attempts": TrailMCPSchema.integer(minimum: 2),
                    ],
                    required: ["outcome"]
                ),
                "scrolled": TrailMCPSchema.object(
                    properties: [
                        "swipes": TrailMCPSchema.integer(minimum: 0),
                        "direction": TrailMCPSchema.string(enum: ScrollDirection.allCases.map(\.rawValue)),
                        "reachedEnd": TrailMCPSchema.boolean(),
                    ],
                    required: ["swipes", "direction", "reachedEnd"]
                ),
                "element": TrailMCPSchema.object(
                    properties: [
                        "state": TrailMCPSchema.string(enum: ElementWaitState.allCases.map(\.rawValue))
                    ],
                    required: ["state"]
                ),
            ],
            required: ["outcome"]
        )
    }

    static func constant(_ value: String) -> Value {
        .object(["type": "string", "const": .string(value)])
    }

    static func boundedInteger(minimum: Int, maximum: Int) -> Value {
        .object([
            "type": "integer",
            "minimum": .int(minimum),
            "maximum": .int(maximum),
        ])
    }
}

/// Shared with `wait_for_element` (`ElementWaitSchemas`): the element wait takes the input
/// tools' own query.
extension InputTool {
    static var sharedElementQuerySchema: Value { elementQuerySchema }
}
