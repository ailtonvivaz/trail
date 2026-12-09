import Foundation

struct DeviceWorkspaceProbeRetryPolicy: Sendable {
    let maximumAttempts: Int
    let initialDelayMilliseconds: Int
    let maximumDelayMilliseconds: Int
    /// How long a started device that is not ready yet keeps being probed past
    /// `maximumAttempts`: a guest booted elsewhere (CLI, MCP) reads started ~15 s before its
    /// Session is ready, and three quick attempts left the workspace on "Input and inspection
    /// are unavailable" with only Retry.
    var bootGrace: Duration = .zero

    static let live = DeviceWorkspaceProbeRetryPolicy(
        maximumAttempts: 3,
        initialDelayMilliseconds: 250,
        maximumDelayMilliseconds: 1_000,
        bootGrace: .seconds(60)
    )

    static let immediate = DeviceWorkspaceProbeRetryPolicy(
        maximumAttempts: 3,
        initialDelayMilliseconds: 0,
        maximumDelayMilliseconds: 0
    )

    func delay(afterFailedAttempt attempt: Int) -> Duration {
        .milliseconds(Self.exponentialDelayMilliseconds(
            attempt: attempt,
            initial: initialDelayMilliseconds,
            maximum: maximumDelayMilliseconds
        ))
    }

    private static func exponentialDelayMilliseconds(
        attempt: Int,
        initial: Int,
        maximum: Int
    ) -> Int {
        guard initial > 0, maximum > 0 else { return 0 }
        let exponent = min(max(0, attempt - 1), 8)
        return min(initial * (1 << exponent), maximum)
    }
}

/// How long a live observation tolerates an unavailable reading before its automatic refresh
/// pauses. The daemon pushes a lasting failure once, so the tolerance is time, not a read count:
/// about three reads' worth, measured as the gap between the last two readings (a
/// slow device reads slower), and never under `minimumDelay`. A non-retryable failure stops at
/// once and never consults this.
struct ObservedFailureTolerance: Sendable {
    static let minimumDelay: Duration = .seconds(3)
    /// The daemon pushes only changes, so on a screen that sat still the gap between two
    /// readings can be minutes; the tolerance never grows past this.
    static let maximumDelay: Duration = .seconds(15)
    static let toleratedReads = 3

    private var lastReadingAt: ContinuousClock.Instant?
    private(set) var lastGap: Duration?

    /// A reading arrived (available or not).
    mutating func recordReading(at instant: ContinuousClock.Instant = .now) {
        if let lastReadingAt { lastGap = instant - lastReadingAt }
        lastReadingAt = instant
    }

    /// A new subscription: readings of the previous one say nothing about it.
    mutating func reset() {
        lastReadingAt = nil
        lastGap = nil
    }

    /// How long an unavailable reading may last before automatic refresh pauses.
    var pauseDelay: Duration {
        Self.pauseDelay(lastGap: lastGap)
    }

    static func pauseDelay(lastGap: Duration?) -> Duration {
        min(maximumDelay, max(minimumDelay, (lastGap ?? .zero) * toleratedReads))
    }
}
