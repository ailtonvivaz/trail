/// A delay that doubles on every step up to a ceiling, for anything that retries or re-reads a
/// device on its own (a Session reopened in a loop, a degraded pull, a poll that sees no change).
/// One shared rule so a cadence never stays at its shortest while the device answers badly or
/// nothing changes.
///
/// A value type: the owner keeps it and calls `next()` for the delay to wait now, `reset()` when
/// the thing it waits for went well (a stable Session, a fresh reading that changed).
public struct RetryBackoff: Sendable, Hashable {
    public let initialNanoseconds: UInt64
    public let ceilingNanoseconds: UInt64
    /// Share of each delay drawn at random and taken off it (0 = none, 0.2 = up to 20% shorter),
    /// so several devices retrying together drift apart.
    public let jitter: Double
    /// How many delays were handed out since the last reset.
    public private(set) var attempts: UInt32 = 0

    public init(initialNanoseconds: UInt64, ceilingNanoseconds: UInt64, jitter: Double = 0) {
        self.initialNanoseconds = max(1, initialNanoseconds)
        self.ceilingNanoseconds = max(self.initialNanoseconds, ceilingNanoseconds)
        self.jitter = min(max(jitter, 0), 1)
    }

    /// The delay before the next try without jitter: `initial * 2^attempts`, capped.
    public var currentNanoseconds: UInt64 {
        let shift = min(attempts, 40)
        let (scaled, overflow) = initialNanoseconds.multipliedReportingOverflow(by: UInt64(1) << UInt64(shift))
        return overflow ? ceilingNanoseconds : min(scaled, ceilingNanoseconds)
    }

    /// The delay to wait now (jittered), and one step further for the next call.
    public mutating func next(random: Double = Double.random(in: 0..<1)) -> UInt64 {
        let base = currentNanoseconds
        attempts &+= 1
        guard jitter > 0 else { return base }
        let cut = Double(base) * jitter * min(max(random, 0), 1)
        return max(1, base - UInt64(cut))
    }

    /// Back to the initial delay.
    public mutating func reset() {
        attempts = 0
    }
}
