import Testing
import TrailRuntime

@Suite("Runtime clock durations")
struct RuntimeClockDurationTests {
    @Test("A deadline on the runtime clock", arguments: [
        (Duration.milliseconds(100), UInt64(7), UInt64(100_000_007)),
        (Duration.seconds(5), UInt64(0), UInt64(5_000_000_000)),
        (Duration.zero, UInt64(42), UInt64(42)),
        (Duration.seconds(-1), UInt64(42), UInt64(42)),
        (Duration.seconds(Int64.max), UInt64(0), UInt64.max),
        (Duration.seconds(1), UInt64.max - 1, UInt64.max),
    ])
    func deadline(timeout: Duration, now: UInt64, expected: UInt64) {
        #expect(monotonicDeadline(after: timeout, from: now) == expected)
    }
}
