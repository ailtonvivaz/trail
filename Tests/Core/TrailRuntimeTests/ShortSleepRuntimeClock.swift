import Synchronization
@testable import TrailRuntime

/// A clock for Runtime tests that cross a settle or poll window.
///
/// A sleep that is short (up to `instantLimitNanoseconds`, a second by default) ends at once and
/// moves time to its deadline: the Runtime's fill-settle, completion-poll and fold late-arrival
/// windows then cost no wall time, and the decisions on top of them see the same time steps as in
/// production. A longer sleep (the policy deadlines: owner drain, teardown, idle retention,
/// heartbeats) waits until it is cancelled, like a real clock that never gets there, so
/// `withRuntimeDeadline` keeps racing the operation instead of firing before it starts.
///
/// Time never moves on its own: a test that awaits a long deadline must not rely on this clock.
final class ShortSleepRuntimeClock: RuntimeClock, Sendable {
    private let instant: Mutex<UInt64>
    private let instantLimitNanoseconds: UInt64

    init(start: UInt64 = 1_000_000_000, instantLimitNanoseconds: UInt64 = 1_000_000_000) {
        instant = Mutex(start)
        self.instantLimitNanoseconds = instantLimitNanoseconds
    }

    func now() -> UInt64 {
        instant.withLock { $0 }
    }

    func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {
        try Task.checkCancellation()
        let remaining = instant.withLock { current -> UInt64? in
            guard deadline > current else { return nil }
            let remaining = deadline - current
            if remaining <= instantLimitNanoseconds { current = deadline }
            return remaining
        }
        guard let remaining else { return }
        if remaining <= instantLimitNanoseconds {
            await Task.yield()
            return
        }
        // Past the limit: never reached; ends only by cancellation.
        try await Task.sleep(for: .seconds(86_400))
    }
}
