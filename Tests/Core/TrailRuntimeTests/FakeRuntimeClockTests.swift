import Testing
import TrailRuntimeTestSupport

struct FakeRuntimeClockTests {
    @Test("Advancing the fake clock resumes only due sleepers")
    func deterministicSleep() async throws {
        let clock = FakeRuntimeClock(now: 10)
        let first = Task { try await clock.sleep(untilMonotonicNanoseconds: 20) }
        let second = Task { try await clock.sleep(untilMonotonicNanoseconds: 30) }
        await clock.waitForPendingSleeps(2)

        clock.advance(to: 20)
        try await first.value
        #expect(clock.pendingSleeps == 1)
        clock.advance(to: 30)
        try await second.value
        #expect(clock.pendingSleeps == 0)
    }

    @Test("Stepping to a sleep's deadline ignores sleeps parked until another instant")
    func stepToSleepDeadline() async throws {
        let clock = FakeRuntimeClock(now: 0)
        // A timeout guard parked on the same clock must not count as the sleep being stepped.
        let guardSleep = Task { try await clock.sleep(untilMonotonicNanoseconds: 1_000) }
        await clock.waitForPendingSleeps(1)
        let poll = Task { try await clock.sleep(untilMonotonicNanoseconds: 10) }

        await clock.advance(toSleepUntil: 10)
        try await poll.value
        #expect(clock.now() == 10)
        #expect(clock.pendingSleeps == 1)

        guardSleep.cancel()
        await #expect(throws: CancellationError.self) { try await guardSleep.value }
    }
}
