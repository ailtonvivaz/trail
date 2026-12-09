import Testing
@testable import TrailRuntime

struct PointerTraceThinningTests {
    @Test func keepsTheWholePathAtHalfTheResolution() {
        let points = (0 ..< 512).map { ScreenVideoAction.Point(x: Double($0) / 512, y: 0.5, ms: UInt64($0) * 8) }
        let thinned = SessionSlot.thinned(points)
        #expect(thinned.first == points.first)
        #expect(thinned.last == points.last)
        #expect(thinned.count == 257)
        #expect(zip(thinned, thinned.dropFirst()).allSatisfy { $0.ms < $1.ms })
    }

    @Test func leavesAShortTraceAlone() {
        let points = [ScreenVideoAction.Point(x: 0, y: 0, ms: 0), ScreenVideoAction.Point(x: 1, y: 1, ms: 10)]
        #expect(SessionSlot.thinned(points) == points)
    }
}
