import ArgumentParser
import TrailClient

/// `trail scroll [value]`: scrolls until an element qualifies, or one page without a target.
/// Same daemon operation as MCP `scroll` and `trail tap --scroll-into-view` (protocol
/// 1.61, J3): the daemon picks the container and the direction and stops at the end of the list.
struct ScrollCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "scroll",
        abstract: "Scroll until an element qualifies, or one page.",
        discussion: """
        With an element query (the VALUE argument, --id, --label, --role, --index; the same query \
        as `trail tap`), scrolls until the element is --until appears, actionable (default) \
        or has-text (with --text), and stops at the end of the list. Without a query it scrolls \
        one page. --direction auto follows the target, or goes down and turns back once at the \
        end; down shows what is below. --within-* names the container to scroll (default: the \
        target's scrollable ancestor, else the largest on screen). Failures report the swipes \
        spent and the last direction.
        """
    )

    @Argument(help: "Exact accessibility ID or visible text of the element to bring in.")
    var value: String?

    @OptionGroup var selector: ElementSelectorOptions

    @Option(name: .long, help: "appears, actionable (default with a query) or has-text.")
    var until: String?

    @Option(name: .long, help: "Text the element must show; only with has-text.")
    var text: String?

    @Option(name: .long, help: "auto (default), up, down, left or right: where the content advances.")
    var direction = ScrollDirection.auto.rawValue

    @Option(name: .customLong("within-id"), help: "Container to scroll: exact accessibility identifier.")
    var withinIdentifier: String?

    @Option(name: .customLong("within-label"), help: "Container to scroll: exact accessibility label.")
    var withinLabel: String?

    @Option(name: .customLong("within-value"), help: "Container to scroll: exact visible text.")
    var withinValue: String?

    @Option(name: .customLong("within-role"), help: "Container to scroll: canonical perception role.")
    var withinRole: String?

    @Option(name: .long, help: "Most swipes to spend (1...\(ScrollLimits.maximumSwipes)).")
    var maxSwipes = ScrollLimits.defaultMaxSwipes

    @Option(name: .long, help: "Total deadline in milliseconds.")
    var timeoutMs = Int(ScrollLimits.defaultTimeoutMilliseconds)

    @Option(name: .long, help: "Scroll the selected app in focus or the focused app.")
    var app: String?

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false


    @Option(
        name: .customLong("expect-screen-reader"),
        help: "on|off: fail with screen_reader_state_mismatch, nothing run, unless the reader is in that state."
    )
    var expectScreenReader: String?

    mutating func run() async throws {
        let options = self
        try await runCommand(command: "scroll", json: json) { environment, output in
            let request = try options.request()
            let selected = try await selectDevice(
                explicitDeviceID: options.device,
                environment: environment,
                output: output
            )
            let result = try await withTrailProgress(
                environment: environment,
                json: options.json,
                stage: "Scrolling…"
            ) {
                do {
                    return try await environment.scroll(selected.deviceID, request)
                } catch let error as TrailClientError {
                    // A direction word can be a real element. Only suggest the flag if lookup failed.
                    guard error.code == .targetNotFound, request.direction == .auto,
                          let value = options.value, let page = ScrollDirection(rawValue: value), page != .auto,
                          options.selector.isEmpty, options.until == nil, options.text == nil,
                          !error.details.contains(where: { $0.key == "remediation" }) else {
                        throw error
                    }
                    let hint = "The positional argument names an element. "
                        + "To scroll one page, use `trail scroll --direction \(value)`."
                    throw TrailClientError(
                        code: error.code,
                        message: error.message,
                        retryable: error.retryable,
                        correlationID: error.correlationID,
                        details: error.details + [.init(key: "remediation", value: hint)],
                        causes: error.causes
                    )
                }
            }
            try output.result(
                command: "scroll",
                json: options.json,
                brief: ScrollBrief(result),
                human: scrollBriefDescription(result)
            )
        }
    }

    func request() throws -> ScrollRequest {
        guard let parsedDirection = ScrollDirection(rawValue: direction) else {
            throw scrollArgumentError(
                "Unknown direction '\(direction)'. Use auto, up, down, left or right.",
                field: "direction"
            )
        }
        guard let timeout = UInt64(exactly: timeoutMs), timeout > 0 else {
            throw scrollArgumentError("The timeout must be greater than zero.", field: "timeoutMs")
        }
        return try ScrollRequest(
            applicationID: app,
            until: condition(),
            direction: parsedDirection,
            within: within(),
            maxSwipes: maxSwipes,
            timeoutMilliseconds: timeout,
            expectScreenReader: try expectScreenReader.map { raw in
                guard let value = ScreenReaderExpectation(rawValue: raw) else {
                    throw scrollArgumentError(
                        "Unknown screen reader expectation '\(raw)'. Use on or off.",
                        field: "expectScreenReader"
                    )
                }
                return value
            }
        )
    }

    /// The target, or `nil` for one page. `--until` and `--text` need a target to talk about.
    func condition() throws -> ElementWaitCondition? {
        guard value != nil || !selector.isEmpty else {
            if until != nil || text != nil {
                throw scrollArgumentError(
                    "--until and --text need an element query (VALUE, --id, --label, --role or --index).",
                    field: "until"
                )
            }
            return nil
        }
        let normalized = until == "has-text" ? ElementWaitUntil.hasText.rawValue : until
        let parsed: ElementWaitUntil
        if let normalized {
            guard let known = ElementWaitUntil(rawValue: normalized), known != .disappears else {
                throw scrollArgumentError(
                    "Unknown scroll condition '\(until ?? "")'. Use appears, actionable or has-text.",
                    field: "until"
                )
            }
            parsed = known
        } else {
            parsed = text == nil ? .actionable : .hasText
        }
        return try ElementWaitCondition(
            query: selector.query(value: value),
            until: parsed,
            text: text
        )
    }

    func within() throws -> ElementQuery? {
        guard withinIdentifier != nil || withinLabel != nil || withinValue != nil || withinRole != nil else {
            return nil
        }
        let role: PerceptionRole?
        if let withinRole {
            guard let parsed = PerceptionRole(rawValue: withinRole) else {
                throw scrollArgumentError(
                    "Unknown perception role '\(withinRole)'.",
                    field: "withinRole"
                )
            }
            role = parsed
        } else {
            role = nil
        }
        return try ElementQuery(
            value: withinValue,
            label: withinLabel,
            accessibilityIdentifier: withinIdentifier,
            role: role
        )
    }
}

func scrollMovementDescription(_ movement: ScrollMovement) -> String {
    var text = "\(movement.swipes) swipe\(movement.swipes == 1 ? "" : "s") \(movement.direction.rawValue)"
    if movement.reachedEnd { text += ", reached the end" }
    return text
}


private func scrollArgumentError(_ message: String, field: String) -> TrailClientError {
    TrailClientError(
        code: .invalidArgument,
        message: message,
        details: [.init(key: "field", value: field)]
    )
}
