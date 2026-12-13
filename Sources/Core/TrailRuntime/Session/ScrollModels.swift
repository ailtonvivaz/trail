import Foundation

/// Where the content advances, as `ScrollDirection`: `down` reveals what is
/// below, so the finger moves up. `auto` picks it from where the target is, or `down` and back.
public enum ScrollDirection: String, Codable, Sendable, Hashable, CaseIterable {
    case auto
    case up
    case down
    case left
    case right

    /// The opposite way along the same axis. `auto` has none.
    var reversed: ScrollDirection {
        switch self {
        case .auto: .auto
        case .up: .down
        case .down: .up
        case .left: .right
        case .right: .left
        }
    }

    /// Whether this direction moves toward the end of the content (`ACTION_SCROLL_FORWARD`).
    var isForward: Bool { self == .down || self == .right }
}

/// One scroll: until an element qualifies, or one page when there is no target. CLI, MCP and
/// Desktop share this request and `DeviceSessionAccess.scroll`.
public struct ScrollRequest: Sendable, Hashable {
    public static let defaultMaxSwipes = 10
    public static let maximumSwipes = 50
    public static let defaultTimeoutMilliseconds: UInt64 = 30_000

    /// Omit to scroll the selected app in focus or the focused app when unselected.
    public let applicationID: String?
    /// The element to bring in, with the element wait's own query and condition. `nil`
    /// scrolls one page.
    public let until: ElementWaitCondition?
    public let direction: ScrollDirection
    /// The container to scroll, by the same query rules. `nil` = the target's scrollable
    /// ancestor, else the largest scrollable on screen.
    public let within: ElementQuery?
    public let maxSwipes: Int
    public let timeoutMilliseconds: UInt64
    /// The reader state this scroll needs; checked before the first read.
    public let expectScreenReader: ScreenReaderExpectation?

    public init(
        applicationID: String? = nil,
        until: ElementWaitCondition? = nil,
        direction: ScrollDirection = .auto,
        within: ElementQuery? = nil,
        maxSwipes: Int = ScrollRequest.defaultMaxSwipes,
        timeoutMilliseconds: UInt64 = ScrollRequest.defaultTimeoutMilliseconds,
        expectScreenReader: ScreenReaderExpectation? = nil
    ) throws {
        if let applicationID {
            _ = try PerceptionRequest(applicationID: applicationID)
        }
        if until?.until == .disappears {
            throw TrailError(
                code: .invalidArgument,
                message: "A scroll brings an element in: use appears, actionable or hasText (wait for disappears instead)."
            )
        }
        guard (1 ... Self.maximumSwipes).contains(maxSwipes) else {
            throw TrailError(
                code: .invalidArgument,
                message: "maxSwipes must be in 1...\(Self.maximumSwipes)."
            )
        }
        guard timeoutMilliseconds > 0,
              timeoutMilliseconds <= SynchronizationLimits.maximumTimeoutMilliseconds
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "The scroll timeout must be in 1...\(SynchronizationLimits.maximumTimeoutMilliseconds) milliseconds."
            )
        }
        self.applicationID = applicationID
        self.until = until
        self.direction = direction
        self.within = within
        self.maxSwipes = maxSwipes
        self.timeoutMilliseconds = timeoutMilliseconds
        self.expectScreenReader = expectScreenReader
    }

    var timeoutNanoseconds: UInt64 { timeoutMilliseconds * 1_000_000 }
}

/// What a scroll did: the part of the receipt the input tools' `scrollIntoView` also carries.
public struct ScrollOutcome: Sendable, Hashable {
    public let swipes: Int
    /// The direction of the last swipe, or the one chosen when none was needed.
    public let direction: ScrollDirection
    /// The scrolled container in the last snapshot; `nil` when no swipe was needed and none
    /// was looked for.
    public let containerID: String?
    /// The container could not move further in `direction` when the scroll ended.
    public let reachedEnd: Bool

    public init(swipes: Int, direction: ScrollDirection, containerID: String?, reachedEnd: Bool) {
        self.swipes = swipes
        self.direction = direction
        self.containerID = containerID
        self.reachedEnd = reachedEnd
    }
}

public struct ScrollResult: Sendable, Hashable {
    public let applicationID: String
    public let outcome: ScrollOutcome
    /// The target as the last read saw it (`until` only).
    public let element: ElementWaitOutcome?
    /// The last Perception read.
    public let terminalSnapshot: PerceptionSnapshot?
    /// The device's reader when the scroll ran. Absent on a device without a reader.
    public internal(set) var screenReader: ScreenReaderState?

    public init(
        applicationID: String,
        outcome: ScrollOutcome,
        element: ElementWaitOutcome?,
        terminalSnapshot: PerceptionSnapshot?
    ) {
        self.applicationID = applicationID
        self.outcome = outcome
        self.element = element
        self.terminalSnapshot = terminalSnapshot
    }
}
