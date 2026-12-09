import Testing
import TrailMirror

@Suite("Hinge fling")
struct HingeFlingTests {
    @Test("A slow release settles only near the ends; between it stays")
    func slowRelease() {
        var fling = HingeFling()
        fling.record(20, at: 1.00)
        fling.record(21, at: 1.05)
        #expect(fling.settle(from: 21, at: 1.05) == 0)
        fling = HingeFling()
        fling.record(90, at: 1.00)
        fling.record(91, at: 1.05)
        #expect(fling.settle(from: 91, at: 1.05) == nil)
        fling = HingeFling()
        fling.record(160, at: 1.00)
        fling.record(159, at: 1.05)
        #expect(fling.settle(from: 159, at: 1.05) == 180)
    }

    @Test("A flick toward an end carries the hinge there")
    func flick() {
        var fling = HingeFling()
        fling.record(80, at: 1.00)
        fling.record(110, at: 1.05)
        // 600°/s coasting 0.15 s: 110 + 90 = 200, past flat.
        #expect(fling.settle(from: 110, at: 1.05) == 180)
        fling = HingeFling()
        fling.record(90, at: 1.00)
        fling.record(70, at: 1.05)
        #expect(fling.settle(from: 70, at: 1.05) == 0)
    }

    @Test("The coast leaves at the release speed and comes to rest at the end")
    func coastCurve() {
        let coast = HingeCoast(from: 150, to: 180, velocity: 600)
        #expect(coast.angle(at: 0) == 150)
        #expect(coast.angle(at: coast.duration) == 180)
        #expect(coast.isFinished(at: coast.duration))
        // Leaves as fast as the curve allows without passing the end (the release speed, capped).
        let step = 0.001
        #expect(abs((coast.angle(at: step) - 150) / step - coast.velocity) < 20)
        #expect(coast.velocity > 0 && coast.velocity <= 600)
        let flick = HingeCoast(from: 60, to: 0, velocity: -400)
        #expect(flick.velocity == -400)
        // Never passes the end, and only moves toward it.
        var previous = 150.0
        for index in 1 ... 50 {
            let angle = coast.angle(at: coast.duration * Double(index) / 50)
            #expect(angle >= previous && angle <= 180)
            previous = angle
        }
    }

    @Test("A slow release eases in; momentum away from the end is dropped")
    func coastFromRest() {
        let slow = HingeCoast(from: 20, to: 0, velocity: 5)
        #expect(slow.duration >= HingeCoast.Timing().minimumDuration)
        #expect(slow.duration <= HingeCoast.Timing().maximumDuration)
        let backward = HingeCoast(from: 20, to: 0, velocity: 200)
        #expect(backward.velocity == 0)
        #expect(backward.angle(at: backward.duration / 2) < 20)
    }

    @Test("Only the last moments count: a pause before letting go is a slow release")
    func pauseBeforeRelease() {
        var fling = HingeFling()
        fling.record(60, at: 1.00)
        fling.record(100, at: 1.05)
        fling.record(100, at: 1.30)
        #expect(fling.settle(from: 100, at: 1.30) == nil)
    }
}
