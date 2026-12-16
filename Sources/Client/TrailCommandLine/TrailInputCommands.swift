import ArgumentParser
import Foundation
import TrailClient

struct InputLeafOptions: ParsableArguments {
    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false


    @Option(name: .long, help: "Require this app for one action. Element actions otherwise expect the selected app in focus.")
    var app: String?

    @Option(name: .long, help: "Completion policy: dispatch, change, or settled.")
    var completion = SynchronizationMode.dispatch.rawValue

    @Option(name: .long, help: "Total synchronization deadline in milliseconds.")
    var timeoutMs = Int(SynchronizationLimits.defaultTimeoutMilliseconds)

    @Option(name: .long, help: "Perception polling interval in milliseconds.")
    var pollMs = Int(SynchronizationLimits.defaultPollIntervalMilliseconds)

    @Option(name: .long, help: "Required quiet window for settled completion, in milliseconds.")
    var quietMs = Int(SynchronizationLimits.defaultQuietWindowMilliseconds)

    @Option(
        name: .long,
        help: "What change and settled watch: semantic (the accessibility tree), visual (the screen image), or semanticAndVisual."
    )
    var signal = SynchronizationSignal.semantic.rawValue

    @Flag(
        name: .customLong("scroll-into-view"),
        help: "Element actions only: scroll until the element is actionable first (as `trail scroll`), then act."
    )
    var scrollIntoView = false

    @Option(
        name: .customLong("expect-screen-reader"),
        help: "on|off: fail with screen_reader_state_mismatch, nothing run, unless the reader is in that state."
    )
    var expectScreenReader: String?

    func screenReaderExpectation() throws -> ScreenReaderExpectation? {
        guard let expectScreenReader else { return nil }
        guard let value = ScreenReaderExpectation(rawValue: expectScreenReader) else {
            throw invalidArgument(
                "Unknown screen reader expectation '\(expectScreenReader)'. Use on or off.",
                field: "expectScreenReader"
            )
        }
        return value
    }

    func completionPolicy(for action: InputAction) throws -> InputCompletionPolicy {
        guard let mode = SynchronizationMode(rawValue: completion) else {
            throw invalidArgument(
                "Unknown completion policy '\(completion)'.",
                field: "completion"
            )
        }
        if mode == .dispatch {
            if case .physical = action, app != nil {
                throw invalidArgument(
                    "--app with physical input requires --completion change or settled.",
                    field: "app"
                )
            }
            return .dispatch
        }
        guard let timeout = UInt64(exactly: timeoutMs),
              let poll = UInt64(exactly: pollMs),
              let quiet = UInt64(exactly: quietMs)
        else {
            throw invalidArgument(
                "Synchronization timing values must be zero or greater.",
                field: "timeoutMs"
            )
        }
        return try InputCompletionPolicy(
            mode: mode,
            signal: try synchronizationSignal(signal),
            applicationID: app,
            timeoutMilliseconds: timeout,
            pollIntervalMilliseconds: poll,
            quietWindowMilliseconds: quiet
        )
    }
}

/// `--signal`, shared by input completion and the explicit waits.
func synchronizationSignal(_ value: String) throws -> SynchronizationSignal {
    guard let signal = SynchronizationSignal(rawValue: value) else {
        throw invalidArgument(
            "Unknown signal '\(value)'. Use semantic, visual, or semanticAndVisual.",
            field: "signal"
        )
    }
    return signal
}

struct ElementSelectorOptions: ParsableArguments {
    @Option(name: .customLong("id"), help: "Exact accessibility identifier.")
    var accessibilityIdentifier: String?

    @Option(name: .long, help: "Exact accessibility label (combines with --id, --role and text).")
    var label: String?

    @Option(name: .long, help: "Canonical perception role.")
    var role: String?

    @Option(name: .long, help: "Zero-based index when an exact query matches more than once.")
    var index: Int?

    var isEmpty: Bool {
        accessibilityIdentifier == nil
            && label == nil
            && role == nil
            && index == nil
    }

    func query(value: String?) throws -> ElementQuery {
        let parsedRole: PerceptionRole?
        if let role {
            guard let value = PerceptionRole(rawValue: role) else {
                throw invalidArgument(
                    "Unknown perception role '\(role)'.",
                    field: "role"
                )
            }
            parsedRole = value
        } else {
            parsedRole = nil
        }
        // `@e23` is the reference the snapshot printed for an element (`e23 button "Pay"`): it
        // names that element whatever its text or identifier. Plain `e23` stays text or an id.
        if let value, value.hasPrefix("@e"), value.dropFirst(2).allSatisfy(\.isNumber), value.count > 2 {
            return try ElementQuery(
                label: label,
                accessibilityIdentifier: accessibilityIdentifier,
                role: parsedRole,
                index: index,
                elementID: value
            )
        }
        return try ElementQuery(
            value: value,
            label: label,
            accessibilityIdentifier: accessibilityIdentifier,
            role: parsedRole,
            index: index
        )
    }
}

struct InputTapCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tap",
        discussion: "--fingers 2...5 taps with that many fingers at once, laid out like a hand around --at or the center of the element."
    )

    @Argument(help: "Exact accessibility ID, visible text, or @eN, the reference a snapshot printed (e23).") var value: String?
    @OptionGroup var leaf: InputLeafOptions
    @Option(name: .long, help: "Normalized point as X,Y.") var at: String?
    @Option(name: .long, help: "Fingers on the screen together, 1...5.") var fingers = 1
    @OptionGroup var selector: ElementSelectorOptions

    mutating func run() async throws {
        try await runInputCommand(
            command: "tap",
            leaf: leaf,
            action: {
                let count = try parseFingers(self.fingers, minimum: 1)
                guard count >= 2 else {
                    return try scopedPointOrElementAction(
                        point: at,
                        value: value,
                        application: try applicationTarget(leaf.app),
                        selector: selector,
                        physical: { .tap(point: $0) },
                        element: { .tap(application: $0, query: $1) }
                    )
                }
                return try multiFingerTarget(
                    point: at,
                    value: value,
                    application: try applicationTarget(leaf.app),
                    selector: selector,
                    physical: { .tap(point: $0, fingers: count) },
                    element: { .tap(fingers: count) }
                )
            }
        )
    }
}

struct InputDoubleTapCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "double-tap")

    @Argument(help: "Exact accessibility ID, visible text, or @eN (a snapshot reference).") var value: String?
    @OptionGroup var leaf: InputLeafOptions
    @Option(name: .long, help: "Normalized point as X,Y.") var at: String?
    @OptionGroup var selector: ElementSelectorOptions

    mutating func run() async throws {
        try await runInputCommand(
            command: "double-tap",
            leaf: leaf,
            action: { try scopedPointOrElementAction(
                point: at,
                value: value,
                application: try applicationTarget(leaf.app),
                selector: selector,
                physical: { .doubleTap(point: $0) },
                element: { .doubleTap(application: $0, query: $1) }
            ) }
        )
    }
}

struct InputLongPressCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "long-press")

    @Argument(help: "Exact accessibility ID, visible text, or @eN (a snapshot reference).") var value: String?
    @OptionGroup var leaf: InputLeafOptions
    @Option(name: .long, help: "Normalized point as X,Y.") var at: String?
    @Option(name: .long, help: "Press duration in milliseconds.") var durationMs = Int(InputDefaults.longPressMilliseconds)
    @OptionGroup var selector: ElementSelectorOptions

    mutating func run() async throws {
        try await runInputCommand(
            command: "long-press",
            leaf: leaf,
            action: {
                let duration = try parseDuration(durationMs, field: "durationMs")
                return try scopedPointOrElementAction(
                    point: at,
                    value: value,
                    application: try applicationTarget(leaf.app),
                    selector: selector,
                    physical: { .longPress(point: $0, duration: duration) },
                    element: { .longPress(application: $0, query: $1, duration: duration) }
                )
            }
        )
    }
}

struct InputSwipeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "swipe",
        discussion: "--fingers 2...5 swipes with that many fingers together, laid out like a hand (a three-finger swipe)."
    )

    @OptionGroup var leaf: InputLeafOptions
    @Option(name: .long, help: "Normalized start point as X,Y.") var from: String
    @Option(name: .long, help: "Normalized end point as X,Y.") var to: String
    @Option(name: .long, help: "Movement duration in milliseconds.") var durationMs = Int(InputDefaults.swipeMilliseconds)
    @Option(name: .long, help: "Fingers moving together, 1...5.") var fingers = 1

    mutating func run() async throws {
        try await runInputCommand(command: "swipe", leaf: leaf) {
            let count = try parseFingers(self.fingers, minimum: 1)
            let start = try parsePoint(from, field: "from")
            let end = try parsePoint(to, field: "to")
            let duration = try parseDuration(durationMs, field: "durationMs")
            guard count >= 2 else {
                return .physical(.swipe(from: start, to: end, duration: duration))
            }
            return .physical(.multiTouch(.swipe(from: start, to: end, fingers: count, duration: duration)))
        }
    }
}

struct InputPinchCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pinch",
        abstract: "Two or more fingers around a point or element: pinch, spread or rotate.",
        discussion: "--scale above 1 spreads the fingers apart (zoom in), below 1 brings them together (zoom out); --degrees turns them (positive is clockwise on screen, -720...720). Both can combine; at least one must change (scale 1 with --degrees is a rotation). The target is --at X,Y or an element (its center); --at 0.5,0.5 is the screen center. Fingers that would leave the screen fail with invalid_argument: move the target or use a scale nearer 1."
    )

    @Argument(help: "Exact accessibility ID, visible text, or @eN (a snapshot reference).") var value: String?
    @OptionGroup var leaf: InputLeafOptions
    @Option(name: .long, help: "Normalized center as X,Y (0.5,0.5 is the screen center).") var at: String?
    @Option(name: .long, help: "Radius multiplier 0.1...10: above 1 spreads (zoom in), below 1 pinches (zoom out).") var scale = 1.0
    @Option(name: .long, help: "Rotation in degrees, -720...720; positive is clockwise on screen.") var degrees = 0.0
    @Option(name: .long, help: "Fingers of the hand that spreads, closes or turns, 2...5.") var fingers = 2
    @Option(name: .long, help: "Movement duration in milliseconds.") var durationMs = Int(InputDefaults.swipeMilliseconds)
    @OptionGroup var selector: ElementSelectorOptions

    mutating func run() async throws {
        try await runInputCommand(command: "pinch", leaf: leaf) {
            let count = try parseFingers(fingers, minimum: 2)
            let duration = try parseDuration(durationMs, field: "durationMs")
            let scale = self.scale
            let degrees = self.degrees
            return try multiFingerTarget(
                point: at,
                value: value,
                application: try applicationTarget(leaf.app),
                selector: selector,
                physical: { .pinch(center: $0, scale: scale, degrees: degrees, fingers: count, duration: duration) },
                element: { .pinch(scale: scale, degrees: degrees, fingers: count, duration: duration) }
            )
        }
    }
}

struct InputDragCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "drag")

    @OptionGroup var leaf: InputLeafOptions
    @Option(name: .long, help: "Normalized start point as X,Y.") var from: String
    @Option(name: .long, help: "Normalized end point as X,Y.") var to: String
    @Option(name: .long, help: "Initial hold duration in milliseconds.") var holdMs = Int(InputDefaults.dragHoldMilliseconds)
    @Option(name: .long, help: "Movement duration in milliseconds.") var durationMs = Int(InputDefaults.dragMoveMilliseconds)

    mutating func run() async throws {
        try await runInputCommand(command: "drag", leaf: leaf) {
            .physical(.drag(
                from: try parsePoint(from, field: "from"),
                to: try parsePoint(to, field: "to"),
                holdDuration: try parseDuration(holdMs, field: "holdMs"),
                moveDuration: try parseDuration(durationMs, field: "durationMs")
            ))
        }
    }
}

struct InputTypeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "type")

    @Argument(help: "Text to type. With --stdin, leave it out: the argument is then the element.") var value: String?
    @Argument(help: "Exact accessibility ID, visible text, or @eN (a snapshot reference).") var element: String?
    @OptionGroup var leaf: InputLeafOptions
    @Flag(name: .long, help: "Read the complete UTF-8 value from standard input.") var stdin = false
    @Flag(name: .long, help: "Type into the currently focused element.") var focused = false
    @OptionGroup var selector: ElementSelectorOptions

    mutating func run() async throws {
        try await runCommand(command: "type", json: leaf.json) { environment, output in
            let (text, target) = try inputTextAndElement(
                command: "type",
                value: value,
                element: element,
                selector: selector,
                useStandardInput: stdin,
                environment: environment
            )
            let action: InputAction
            if focused {
                guard target == nil, selector.isEmpty else {
                    throw invalidArgument(
                        "--focused cannot be combined with element selectors.",
                        field: "focused"
                    )
                }
                action = .physical(.typeFocused(text: text))
            } else {
                guard target != nil || !selector.isEmpty else {
                    throw invalidArgument(
                        "type needs an element to type into, or --focused for the element that has focus.",
                        field: "element"
                    )
                }
                action = .element(.type(
                    application: try applicationTarget(leaf.app),
                    query: try selector.query(value: target),
                    text: text
                ))
            }
            try await performInput(
                command: "type",
                leaf: leaf,
                action: action,
                environment: environment,
                output: output
            )
        }
    }
}

struct InputFillCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "fill",
        abstract: "Replace a field's whole value, then read it back.",
        discussion: """
        Unlike `type`, which appends at the caret, `fill` clears the field first. The result says \
        what the field read afterwards: matched, transformed (an input mask formatted it) or \
        unverifiable (secure or unreadable). A field holding neither the text nor a masked form \
        of it fails with fill_verification_failed; read the screen before running it again.
        """
    )

    @Argument(help: "Text to fill; an empty value clears. With --stdin, leave it out: the argument is then the element.") var value: String?
    @Argument(help: "Exact accessibility ID, visible text, or @eN (a snapshot reference).") var element: String?
    @OptionGroup var leaf: InputLeafOptions
    @Flag(name: .long, help: "Read the complete UTF-8 value from standard input.") var stdin = false
    @OptionGroup var selector: ElementSelectorOptions

    mutating func run() async throws {
        try await runCommand(command: "fill", json: leaf.json) { environment, output in
            let (text, target) = try inputTextAndElement(
                command: "fill",
                value: value,
                element: element,
                selector: selector,
                useStandardInput: stdin,
                environment: environment
            )
            try await performInput(
                command: "fill",
                leaf: leaf,
                action: .element(.fill(
                    application: try applicationTarget(leaf.app),
                    query: try selector.query(value: target),
                    text: text
                )),
                environment: environment,
                output: output
            )
        }
    }
}

struct InputClearCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clear-text",
        abstract: "Empty a field, then read it back (a fill with no text)."
    )

    @Argument(help: "Exact accessibility ID, visible text, or @eN (a snapshot reference).") var element: String?
    @OptionGroup var leaf: InputLeafOptions
    @OptionGroup var selector: ElementSelectorOptions

    mutating func run() async throws {
        try await runInputCommand(command: "clear-text", leaf: leaf) {
            .element(.fill(
                application: try applicationTarget(leaf.app),
                query: try selector.query(value: element),
                text: ""
            ))
        }
    }
}

struct InputKeyCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "press-key")

    @Argument(help: ArgumentHelp(
        "Key name: \(InputKey.allCases.map(\.rawValue).joined(separator: ", "))."
    )) var key: String
    @Option(
        name: .long,
        help: ArgumentHelp(
            "Modifier held around the key; repeat for several: "
                + "\(InputKeyModifier.allCases.map(\.rawValue).joined(separator: ", ")).",
            valueName: "modifier"
        )
    ) var modifier: [String] = []
    @OptionGroup var leaf: InputLeafOptions

    mutating func run() async throws {
        try await runInputCommand(
            command: "press-key",
            leaf: leaf,
            action: {
                guard let value = InputKey(rawValue: key) else {
                    throw invalidArgument(
                        "Unknown input key '\(key)'. Valid keys: "
                            + InputKey.allCases.map(\.rawValue).joined(separator: ", ") + ".",
                        field: "key"
                    )
                }
                var modifiers = Set<InputKeyModifier>()
                for name in modifier {
                    guard let parsed = InputKeyModifier(rawValue: name) else {
                        throw invalidArgument(
                            "Unknown key modifier '\(name)'. Valid modifiers: "
                                + InputKeyModifier.allCases.map(\.rawValue).joined(separator: ", ") + ".",
                            field: "modifier"
                        )
                    }
                    modifiers.insert(parsed)
                }
                return .physical(.pressKey(value, modifiers: modifiers))
            }
        )
    }
}

struct InputHomeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "home")
    @OptionGroup var leaf: InputLeafOptions

    mutating func run() async throws {
        try await runInputCommand(
            command: "home",
            leaf: leaf,
            action: { .physical(.home) }
        )
    }
}

struct InputBackCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "back")

    @OptionGroup var leaf: InputLeafOptions
    @Flag(name: .long, help: "On iOS, try an edge swipe and require a visible change.")
    var bestEffort = false

    mutating func run() async throws {
        try await runCommand(command: "back", json: leaf.json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: leaf.device,
                environment: environment,
                output: output
            )
            let action: InputAction
            let policy: InputCompletionPolicy
            if bestEffort {
                guard let timeout = UInt64(exactly: leaf.timeoutMs),
                      let poll = UInt64(exactly: leaf.pollMs),
                      let quiet = UInt64(exactly: leaf.quietMs)
                else {
                    throw invalidArgument(
                        "Synchronization timing values must be zero or greater.",
                        field: "timeoutMs"
                    )
                }
                action = .physical(.back(bestEffort: true))
                policy = try InputCompletionPolicy(
                    mode: .change,
                    signal: .visual,
                    timeoutMilliseconds: timeout,
                    pollIntervalMilliseconds: poll,
                    quietWindowMilliseconds: quiet
                )
            } else {
                action = .physical(.back(bestEffort: false))
                policy = try leaf.completionPolicy(for: action)
            }
            let receipt = try await withTrailProgress(
                environment: environment,
                json: leaf.json,
                stage: "Performing Back…"
            ) {
                try await environment.performInput(
                    selected.deviceID,
                    action,
                    policy,
                    false,
                    try leaf.screenReaderExpectation()
                )
            }
            try output.inputResult(command: "back", receipt: receipt, leaf: leaf)
        }
    }
}

struct InputAppSwitcherCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "app-switcher")
    @OptionGroup var leaf: InputLeafOptions

    mutating func run() async throws {
        try await runInputCommand(
            command: "app-switcher",
            leaf: leaf,
            action: { .physical(.appSwitcher) }
        )
    }
}

struct InputShakeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "shake")
    @OptionGroup var leaf: InputLeafOptions

    mutating func run() async throws {
        try await runInputCommand(
            command: "shake",
            leaf: leaf,
            action: { .physical(.shake) }
        )
    }
}

struct InputButtonCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "press-button",
        abstract: "Press a hardware button on the device body (down, hold, up)."
    )

    @Argument(help: ArgumentHelp(
        "Button: \(HardwareButton.allCases.map(\.rawValue).joined(separator: ", ")). Only the ones the device has."
    )) var button: String
    @Option(name: .long, help: "How long the button stays down, in milliseconds (0...10000). The device decides what a long hold means.")
    var hold: UInt64 = InputDefaults.buttonHoldMilliseconds
    @OptionGroup var leaf: InputLeafOptions

    mutating func run() async throws {
        try await runInputCommand(
            command: "press-button",
            leaf: leaf,
            action: {
                guard let value = HardwareButton(rawValue: button) else {
                    throw invalidArgument(
                        "Unknown hardware button '\(button)'. Valid buttons: "
                            + HardwareButton.allCases.map(\.rawValue).joined(separator: ", ") + ".",
                        field: "button"
                    )
                }
                return .physical(.pressButton(value, hold: try InputDuration(milliseconds: hold)))
            }
        )
    }
}

private func runInputCommand(
    command: String,
    leaf: InputLeafOptions,
    action: () throws -> InputAction
) async throws {
    try await runCommand(command: command, json: leaf.json) { environment, output in
        try await performInput(
            command: command,
            leaf: leaf,
            action: try action(),
            environment: environment,
            output: output
        )
    }
}

private func performInput(
    command: String,
    leaf: InputLeafOptions,
    action: InputAction,
    environment: TrailCommandEnvironment,
    output: TrailCommandOutput
) async throws {
    let policy = try leaf.completionPolicy(for: action)
    if leaf.scrollIntoView {
        guard case .element = action else {
            throw invalidArgument(
                "--scroll-into-view only applies to an element action, not to a point or a key.",
                field: "scrollIntoView"
            )
        }
    }
    let selected = try await selectDevice(
        explicitDeviceID: leaf.device,
        environment: environment,
        output: output
    )
    let receipt = try await withTrailProgress(
        environment: environment,
        json: leaf.json,
        stage: leaf.scrollIntoView ? "Scrolling to the element and performing input…" : "Performing input…"
    ) {
        try await environment.performInput(
            selected.deviceID,
            action,
            policy,
            leaf.scrollIntoView,
            try leaf.screenReaderExpectation()
        )
    }
    try output.inputResult(command: command, receipt: receipt, leaf: leaf)
}

private func scopedPointOrElementAction(
    point: String?,
    value: String?,
    application: ApplicationTarget,
    selector: ElementSelectorOptions,
    physical: (NormalizedPoint) -> PhysicalInputAction,
    element: (ApplicationTarget, ElementQuery) -> ElementInputAction
) throws -> InputAction {
    if let point {
        guard value == nil, selector.isEmpty else {
            throw invalidArgument(
                "--at cannot be combined with element selectors.",
                field: "at"
            )
        }
        return .physical(physical(try parsePoint(point, field: "at")))
    }
    guard value != nil || !selector.isEmpty else {
        throw invalidArgument("The action requires --at or an element query.", field: "query")
    }
    return .element(element(application, try selector.query(value: value)))
}

/// A multi-finger gesture aimed at `--at X,Y` or at the center of an element.
private func multiFingerTarget(
    point: String?,
    value: String?,
    application: ApplicationTarget,
    selector: ElementSelectorOptions,
    physical: (NormalizedPoint) -> MultiTouchGesture,
    element: () -> ElementMultiTouch
) throws -> InputAction {
    if let point {
        guard value == nil, selector.isEmpty else {
            throw invalidArgument("--at cannot be combined with element selectors.", field: "at")
        }
        return .physical(.multiTouch(physical(try parsePoint(point, field: "at"))))
    }
    guard value != nil || !selector.isEmpty else {
        throw invalidArgument("The action requires --at or an element query.", field: "query")
    }
    return .element(.multiTouch(application: application, query: try selector.query(value: value), gesture: element()))
}

private func applicationTarget(_ identifier: String?) throws -> ApplicationTarget {
    if let identifier { return try ApplicationTarget(identifier: identifier) }
    return .foreground
}

private func parsePoint(_ value: String, field: String) throws -> NormalizedPoint {
    let parts = value.split(separator: ",", omittingEmptySubsequences: false)
    guard parts.count == 2,
          let x = Double(parts[0]),
          let y = Double(parts[1])
    else {
        throw invalidArgument("Expected a normalized point in X,Y form.", field: field)
    }
    return try NormalizedPoint(x: x, y: y)
}

private func parseFingers(_ value: Int, minimum: Int) throws -> Int {
    guard (minimum ... MultiTouchGesture.maximumFingers).contains(value) else {
        throw invalidArgument(
            "--fingers must be within \(minimum)...\(MultiTouchGesture.maximumFingers).",
            field: "fingers"
        )
    }
    return value
}

private func parseDuration(_ value: Int, field: String) throws -> InputDuration {
    guard let milliseconds = UInt64(exactly: value) else {
        throw invalidArgument("Duration must be zero or greater.", field: field)
    }
    return try InputDuration(milliseconds: milliseconds)
}

/// The text and the element of `type` and `fill`. With `--stdin` the text is never an argument, so
/// a lone argument can only name the element; beside `--id` or `--label`, which already name it, the
/// argument is a text given twice.
private func inputTextAndElement(
    command: String,
    value: String?,
    element: String?,
    selector: ElementSelectorOptions,
    useStandardInput: Bool,
    environment: TrailCommandEnvironment
) throws -> (text: String, element: String?) {
    guard useStandardInput else {
        guard let value else {
            throw invalidArgument("Provide the text as an argument or with --stdin.", field: "text")
        }
        return (value, element)
    }
    let isNamedByOption = selector.accessibilityIdentifier != nil || selector.label != nil
    guard element == nil, value == nil || !isNamedByOption else {
        throw invalidArgument(
            "With --stdin the text comes from standard input, so pass only the element: "
                + "trail \(command) --stdin <element>.",
            field: "text"
        )
    }
    return (try standardInputText(environment: environment), value)
}

private func standardInputText(environment: TrailCommandEnvironment) throws -> String {
    let data = try environment.readStandardInput()
    guard data.count <= InputLimits.maximumTextBytes,
          let value = String(data: data, encoding: .utf8)
    else {
        throw invalidArgument("Standard input must be valid UTF-8 within 16384 bytes.", field: "stdin")
    }
    return value
}

extension TrailCommandOutput {
    /// An input receipt as its `ActionBrief`.
    fileprivate func inputResult(command: String, receipt: ActionReceipt, leaf: InputLeafOptions) throws {
        try result(
            command: command,
            json: leaf.json,
            brief: ActionBrief(receipt),
            human: inputBriefDescription(receipt)
        )
    }
}

private func invalidArgument(_ message: String, field: String) -> TrailClientError {
    TrailClientError(
        code: .invalidArgument,
        message: message,
        details: [.init(key: "field", value: field)]
    )
}
