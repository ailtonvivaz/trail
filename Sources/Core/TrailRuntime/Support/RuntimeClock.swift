import Foundation

public protocol RuntimeClock: Sendable {
    func now() -> UInt64
    func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws
}

extension RuntimeClock {
    /// Sleeps `duration` on this clock, so a timeout or a grace follows an injected clock (tests
    /// advance a fake one instead of waiting).
    public func sleep(for duration: Duration) async throws {
        try await sleep(untilMonotonicNanoseconds: monotonicDeadline(after: duration, from: now()))
    }
}

/// `now` plus `duration` in a `RuntimeClock`'s nanoseconds, saturating instead of overflowing; a
/// negative duration is `now`.
public func monotonicDeadline(after duration: Duration, from now: UInt64) -> UInt64 {
    let components = duration.components
    guard components.seconds >= 0, components.attoseconds >= 0 else { return now }
    let (whole, overflow) = UInt64(components.seconds).multipliedReportingOverflow(by: 1_000_000_000)
    guard !overflow else { return UInt64.max }
    let (span, spanOverflow) = whole.addingReportingOverflow(UInt64(components.attoseconds / 1_000_000_000))
    guard !spanOverflow else { return UInt64.max }
    let (result, resultOverflow) = now.addingReportingOverflow(span)
    return resultOverflow ? UInt64.max : result
}

public struct ContinuousRuntimeClock: RuntimeClock {
    private static let clock = ContinuousClock()
    private static let origin = clock.now

    public init() {}

    public func now() -> UInt64 {
        let components = Self.origin.duration(to: Self.clock.now).components
        guard components.seconds >= 0, components.attoseconds >= 0 else {
            return 0
        }
        let seconds = UInt64(components.seconds)
        let nanoseconds = UInt64(components.attoseconds / 1_000_000_000)
        let (whole, overflow) = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        guard !overflow else { return UInt64.max }
        let (result, additionOverflow) = whole.addingReportingOverflow(nanoseconds)
        return additionOverflow ? UInt64.max : result
    }

    public func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {
        let current = now()
        guard deadline > current else { return }
        let remaining = min(deadline - current, UInt64(Int64.max))
        try await Self.clock.sleep(for: .nanoseconds(Int64(remaining)))
    }
}

public protocol RuntimeIDGenerator: Sendable {
    func makeID(prefix: String) -> String
}

public struct UUIDRuntimeIDGenerator: RuntimeIDGenerator {
    public init() {}

    public func makeID(prefix: String) -> String {
        "\(prefix)-\(UUID().uuidString.lowercased())"
    }
}
