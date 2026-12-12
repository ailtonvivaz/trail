import Foundation

extension DeviceSessionAccess {
    /// `scroll` (J3): one implementation for CLI, MCP and Desktop, and the one `scrollIntoView`
    /// runs before an element action. Reads Perception with the tap's resolver, swipes inside the
    /// container through the Session's input queue, and judges "reached" with the element wait's
    /// own verdict (`ScrollEngine`).
    public func scroll(_ request: ScrollRequest) async throws -> ScrollResult {
        let reader = try await screenReaderForAction(expecting: request.expectScreenReader)
        var result = try await scrollBody(request)
        result.screenReader = reader
        return result
    }

    private func scrollBody(_ request: ScrollRequest) async throws -> ScrollResult {
        let applicationID = try await scrollApplicationID(request.applicationID)
        let perceptionRequest = try PerceptionRequest(applicationID: applicationID)
        let clock = runtimeClock
        let deadline = runtimeDeadline(after: request.timeoutNanoseconds, clock: clock)
        let access = self
        // Each swipe settles on its own Perception, which is the next read: the swipe's momentum
        // ends inside it instead of in the next comparison.
        let lastSwipe = SwipeScreenChange()
        let settle = try InputCompletionPolicy(
            mode: .settled,
            signal: .semanticAndVisual,
            applicationID: applicationID,
            timeoutMilliseconds: min(3_000, request.timeoutMilliseconds),
            pollIntervalMilliseconds: min(100, request.timeoutMilliseconds),
            quietWindowMilliseconds: min(300, request.timeoutMilliseconds)
        )
        return try await ScrollEngine.run(
            request,
            applicationID: applicationID,
            deadline: deadline,
            clock: clock,
            read: {
                try await access.capturePerceptionSnapshot(perceptionRequest)
            },
            swipe: { gesture in
                let receipt = try await access.performInput(
                    InputActionRequest(
                        actionID: UUID().uuidString.lowercased(),
                        action: .physical(.swipe(from: gesture.from, to: gesture.to, duration: gesture.duration)),
                        completion: settle,
                        scrollsPastScreenReader: true
                    )
                )
                lastSwipe.set(receipt.synchronization?.changed ?? false)
                return receipt.synchronization?.terminalSnapshot
            },
            probeCoverage: { grounding in
                try await access.scrollElementCoverage(of: grounding)
            },
            swipeChangedScreen: { lastSwipe.value }
        )
    }

    /// the input tools with `scrollIntoView` (J3): the same scroll, until the element is actionable,
    /// before the action. `nil` when the request did not ask for it.
    func scrollIntoView(for request: InputActionRequest) async throws -> ScrollOutcome? {
        guard request.scrollIntoView, case let .element(action) = request.action else { return nil }
        let applicationID: String? = switch action.application {
        case let .identifier(identifier): identifier
        case .foreground: nil
        }
        let scrolled = try await scroll(
            ScrollRequest(
                applicationID: applicationID,
                until: ElementWaitCondition(query: action.query, until: .actionable),
                direction: .auto
            )
        )
        return scrolled.outcome
    }

    private func scrollApplicationID(_ requested: String?) async throws -> String {
        if let requested { return requested }
        let context = try await applicationContextSnapshot()
        guard let selected = context.selectedApplicationID else {
            throw TrailError(
                code: .applicationNotForeground,
                message: "No application is selected; pass the application to scroll."
            )
        }
        return selected
    }

    private func scrollElementCoverage(of grounding: GroundedElement) async throws -> ElementCoverage? {
        do {
            return try await withPlatformConnection(as: (any ElementObservationConnection).self) {
                try await $0.elementCoverage(of: grounding)
            }
        } catch let error as TrailError where error.isMissingPlatformConnection {
            RuntimeLog.debug(category: "scroll", "scroll_coverage_unknown reason=no_platform_hit_test")
            return nil
        }
    }
}

/// Whether the screen changed during the wait of the last swipe of a scroll, read by the engine
/// when the accessibility tree says it did not.
private final class SwipeScreenChange: @unchecked Sendable {
    private let lock = NSLock()
    private var changed = false

    var value: Bool { lock.withLock { changed } }

    func set(_ newValue: Bool) { lock.withLock { changed = newValue } }
}
