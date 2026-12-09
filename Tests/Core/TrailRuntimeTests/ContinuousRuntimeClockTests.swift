import Testing
@testable import TrailRuntime

@Suite("Continuous runtime clock")
struct ContinuousRuntimeClockTests {
    @Test("Independent instances share one process-wide monotonic timebase")
    func instancesAreComparable() {
        let first = ContinuousRuntimeClock()
        let firstSample = first.now()

        let second = ContinuousRuntimeClock()
        let secondSample = second.now()

        #expect(secondSample >= firstSample)
    }
}
