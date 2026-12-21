import CoreGraphics
import Testing
@testable import TrailMedia

struct TouchTrailTests {
    @Test func barelyMovingIsATap() {
        var trail = TouchTrail()
        trail.began(at: CGPoint(x: 0.5, y: 0.5), time: 0)
        trail.moved(to: CGPoint(x: 0.503, y: 0.5), time: 0.05)
        trail.ended(at: CGPoint(x: 0.502, y: 0.501), time: 0.1)
        #expect(trail.isTap)
        #expect(trail.liftTime == 0.1)
    }

    @Test func movingIsASwipe() {
        var trail = TouchTrail()
        trail.began(at: CGPoint(x: 0.2, y: 0.2), time: 0)
        trail.moved(to: CGPoint(x: 0.4, y: 0.3), time: 0.1)
        trail.ended(at: CGPoint(x: 0.6, y: 0.4), time: 0.2)
        #expect(!trail.isTap)
    }

    @Test func dropsSamplesOlderThanTheTrail() {
        var trail = TouchTrail()
        trail.began(at: .zero, time: 0)
        for step in 1 ... 200 {
            trail.moved(to: CGPoint(x: Double(step) / 200, y: 0), time: Double(step) / 100)
        }
        let oldest = trail.samples.dropFirst().first?.time ?? 0
        #expect(trail.samples.count < 60)
        #expect(2 - oldest <= TouchTrail.lifetime + 0.11)
    }

    @Test func showsUntilTheTailIsGone() {
        var trail = TouchTrail()
        #expect(!trail.isVisible(at: 0))
        trail.began(at: .zero, time: 0)
        trail.ended(at: CGPoint(x: 0.5, y: 0), time: 1)
        #expect(trail.isVisible(at: 1 + TouchTrail.tailSeconds - 0.01))
        #expect(!trail.isVisible(at: 1 + TouchTrail.tailSeconds + 0.01))
    }

    @Test func smoothingKeepsTheEnds() {
        let samples = (0 ... 40).map { index in
            TouchTrail.Sample(
                point: CGPoint(x: Double(index) * 5, y: index.isMultiple(of: 2) ? 2 : -2),
                time: Double(index) / 100
            )
        }
        let curve = TouchTrail.smoothed(samples, spacing: 3, step: 1.5)
        #expect(curve.first?.point == samples.first?.point)
        #expect(curve.last?.point == samples.last?.point)
        // The zigzag between the ends is averaged away.
        let middle = curve[curve.count / 2].point
        #expect(abs(middle.y) < 1)
    }

    @Test func drawsUnderTheFingerAndNowhereElse() throws {
        var trail = TouchTrail()
        trail.began(at: CGPoint(x: 0.2, y: 0.5), time: 0)
        trail.moved(to: CGPoint(x: 0.5, y: 0.5), time: 0.1)
        let pixels = try render(trail, at: 0.1)
        #expect(pixels.alpha(x: 50, y: 50) > 0)
        #expect(pixels.alpha(x: 50, y: 5) == 0)
    }

    @Test func timelineRebuildsTheTrailAsDrawnLive() {
        let action = VideoTimeline.Action(
            t: 1_000_000_000,
            name: "touch",
            driver: "desktop",
            points: [
                .init(x: 0.1, y: 0.5, ms: 0),
                .init(x: 0.3, y: 0.5, ms: 100),
                .init(x: 0.5, y: 0.5, ms: 200),
            ],
            durationMilliseconds: 200
        )
        let timeline = VideoTimeline(holds: [], uprights: [], actions: [action], foldable: false)

        #expect(timeline.touchTrails(at: 900_000_000).isEmpty)
        let during = timeline.touchTrails(at: 1_150_000_000)
        #expect(during.count == 1)
        #expect(during.first?.trail.liftTime == nil)
        let head = during.first?.trail.samples.last?.point
        #expect(abs((head?.x ?? 0) - 0.4) < 1e-9)

        let lifted = timeline.touchTrails(at: 1_300_000_000)
        #expect(lifted.first?.trail.liftTime == 0.2)
        #expect(lifted.first?.trail.isTap == false)
        #expect(timeline.touchTrails(at: 1_200_000_000 + UInt64((TouchTrail.tailSeconds + 0.01) * 1e9)).isEmpty)
    }

    @Test("A double tap is drawn as two taps, the second after the mirror's gap")
    func timelineDrawsADoubleTapTwice() {
        let action = VideoTimeline.Action(
            t: 1_000_000_000,
            name: "doubleTap",
            driver: "agent",
            points: [.init(x: 0.5, y: 0.25, ms: 0)],
            durationMilliseconds: 0
        )
        let timeline = VideoTimeline(holds: [], uprights: [], actions: [action], foldable: false)
        let gap = UInt64(TouchTrail.doubleTapGapSeconds * 1e9)

        #expect(timeline.touchTrails(at: 1_000_000_000 + gap / 2).map(\.time) == [Double(gap / 2) / 1e9])
        #expect(timeline.touchTrails(at: 1_000_000_000 + gap + 10_000_000).map(\.time) == [
            Double(gap + 10_000_000) / 1e9,
            0.01,
        ])
    }

    @Test func replayingASwipeFollowsItsDurationThenLifts() {
        let path = [
            TouchTrail.PathPoint(point: CGPoint(x: 0.2, y: 0.8), seconds: 0),
            TouchTrail.PathPoint(point: CGPoint(x: 0.2, y: 0.2), seconds: 0.4),
        ]
        let midway = TouchTrail.replaying(path, duration: 0.4, at: 0.2)
        #expect(midway.liftTime == nil)
        #expect(abs((midway.samples.last?.point.y ?? 0) - 0.5) < 1e-9)

        let lifted = TouchTrail.replaying(path, duration: 0.4, at: 0.5)
        #expect(lifted.liftTime == 0.4)
        #expect(lifted.isTap == false)
        #expect(lifted.samples.last?.point == CGPoint(x: 0.2, y: 0.2))
    }

    @Test func replayingATapRipplesWhereItLanded() {
        let path = [TouchTrail.PathPoint(point: CGPoint(x: 0.5, y: 0.5), seconds: 0)]
        let trail = TouchTrail.replaying(path, duration: 0, at: 0.1)
        #expect(trail.isTap)
        #expect(trail.liftTime == 0)
        #expect(trail.isVisible(at: 0.1))
        #expect(!trail.isVisible(at: TouchTrail.tailSeconds + 0.01))
        #expect(TouchTrail.replaying([], duration: 0, at: 0).isEmpty)
    }

    private struct Pixels {
        let width: Int
        let bytes: [UInt8]
        func alpha(x: Int, y: Int) -> UInt8 { bytes[(y * width + x) * 4 + 3] }
    }

    private func render(_ trail: TouchTrail, at time: Double) throws -> Pixels {
        let size = 100
        let context = try #require(CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.translateBy(x: 0, y: CGFloat(size))
        context.scaleBy(x: 1, y: -1)
        trail.draw(in: context, at: time, color: CGColor(srgbRed: 0, green: 0.48, blue: 1, alpha: 1)) { point in
            CGPoint(x: point.x * Double(size), y: point.y * Double(size))
        }
        let data = try #require(context.data)
        let bytes = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: size * size * 4))
        return Pixels(width: size, bytes: bytes)
    }

    @Test("The ring keeps a finger's size: a phone as before, a foldable's square inner panel like its cover")
    func ringKeepsFingerSize() {
        // iPhone 17 Pro, 1206×2622 px at 3x: the old short-side rule gave 1206 / 320 px per point.
        let phone = TouchTrail.unit(width: 1_206, height: 2_622)
        #expect(abs(phone / (1_206.0 / 320) - 1) < 0.05)
        // Pixel 9 Pro Fold at 2.625 px per dp: cover 1080×2424, inner 2076×2152.
        let cover = TouchTrail.unit(width: 1_080, height: 2_424) / 2.625
        let inner = TouchTrail.unit(width: 2_076, height: 2_152) / 2.625
        #expect(abs(inner / cover - 1) < 0.15)
        #expect(TouchTrail.unit(width: 2_152, height: 2_076) == TouchTrail.unit(width: 2_076, height: 2_152))
    }
}
