import Foundation

/// Where the content advances (J3): `down` reveals what is below, so the finger
/// moves up. `auto` follows the target, or goes `down` and turns back once at the end.
public enum ScrollDirection: String, Codable, Hashable, Sendable, CaseIterable {
    case auto
    case up
    case down
    case left
    case right
}

/// What a scroll did. The same value is `ActionReceipt.scroll` after `scrollIntoView`.
public struct ScrollOutcome: Codable, Hashable, Sendable {
    public let swipes: Int
    /// The direction of the last swipe, or the one chosen when none was needed.
    public let direction: ScrollDirection
    /// The scrolled container in the last snapshot.
    public let containerID: String?
    /// The container could not move further in `direction` when the scroll ended.
    public let reachedEnd: Bool

    public init(swipes: Int, direction: ScrollDirection, containerID: String? = nil, reachedEnd: Bool) {
        self.swipes = swipes
        self.direction = direction
        self.containerID = containerID
        self.reachedEnd = reachedEnd
    }

    private enum CodingKeys: String, CodingKey {
        case swipes, direction
        case containerID = "containerId"
        case reachedEnd
    }
}

/// Limits of one scroll, the runtime's own.
public enum ScrollLimits {
    public static let defaultMaxSwipes = 10
    public static let maximumSwipes = 50
    public static let defaultTimeoutMilliseconds: UInt64 = 30_000
}

/// `POST /v0/scrolls`: until an element qualifies, or one page without `until`.
public struct ScrollRequest: Codable, Hashable, Sendable {
    /// The scrolled application; `nil` = the Session's selected one.
    public let applicationID: String?
    /// The element to bring in (`appears`, `actionable` or `hasText`); `nil` scrolls one page.
    public let until: ElementWaitCondition?
    public let direction: ScrollDirection
    /// The container to scroll; `nil` = the target's scrollable ancestor, else the largest one.
    public let within: ElementQuery?
    public let maxSwipes: Int
    public let timeoutMilliseconds: UInt64
    /// The reader state the scroll needs; a different one fails before it runs.
    public let expectScreenReader: ScreenReaderExpectation?

    public init(
        applicationID: String? = nil,
        until: ElementWaitCondition? = nil,
        direction: ScrollDirection = .auto,
        within: ElementQuery? = nil,
        maxSwipes: Int = ScrollLimits.defaultMaxSwipes,
        timeoutMilliseconds: UInt64 = ScrollLimits.defaultTimeoutMilliseconds,
        expectScreenReader: ScreenReaderExpectation? = nil
    ) throws {
        if until?.until == .disappears {
            throw TrailClientError(
                code: .invalidArgument,
                message: "A scroll brings an element in: use appears, actionable or hasText (wait for disappears instead)."
            )
        }
        guard (1 ... ScrollLimits.maximumSwipes).contains(maxSwipes) else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "maxSwipes must be in 1...\(ScrollLimits.maximumSwipes).",
                details: [.init(key: "field", value: "maxSwipes")]
            )
        }
        guard (1 ... SynchronizationLimits.maximumTimeoutMilliseconds).contains(timeoutMilliseconds) else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The scroll timeout must be in 1...\(SynchronizationLimits.maximumTimeoutMilliseconds) milliseconds.",
                details: [.init(key: "field", value: "timeoutMs")]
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
}

public struct ScrollResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let applicationID: String
    public let scroll: ScrollOutcome
    /// The target as the last read saw it (`until` only).
    public let element: ElementWaitOutcome?
    /// The last Perception read (the agent's compact projection for MCP).
    public let terminalSnapshot: PerceptionSnapshot?
    /// The device's screen reader when the scroll ran.
    public let screenReader: ScreenReaderState?
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        applicationID: String,
        scroll: ScrollOutcome,
        element: ElementWaitOutcome? = nil,
        terminalSnapshot: PerceptionSnapshot? = nil,
        screenReader: ScreenReaderState? = nil,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.applicationID = applicationID
        self.scroll = scroll
        self.element = element
        self.terminalSnapshot = terminalSnapshot
        self.screenReader = screenReader
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case applicationID = "applicationId"
        case scroll, element, terminalSnapshot, screenReader, metadata
    }
}
