import QuartzCore
import simd

/// The 3D mirror's Sacudir: the same beats as the 2D shake (`ShakeEffect`), in meters and degrees,
/// each swing smaller than the last and a soft settle into rest; a little yaw reads as a hand.
public struct FoldShake {
    public struct Offset: Equatable, Sendable {
        public var x: Float = 0
        public var roll: Float = 0
        public var yaw: Float = 0
    }

    private static let beats: [Offset] = [
        Offset(x: -0.004, roll: -2, yaw: 4),
        Offset(x: 0.004, roll: 2, yaw: -4),
        Offset(x: -0.003, roll: -1.4, yaw: 3),
        Offset(x: 0.0025, roll: 0.9, yaw: -2),
        Offset(x: -0.001, roll: -0.4, yaw: 1),
    ]
    private static let beat: CFTimeInterval = 0.06
    private static let settle: CFTimeInterval = 0.18

    public let start: CFTimeInterval

    public init(start: CFTimeInterval) {
        self.start = start
    }

    public static var duration: CFTimeInterval { beat * Double(beats.count) + settle }

    public func isFinished(at now: CFTimeInterval) -> Bool { now - start >= Self.duration }

    public func offset(at now: CFTimeInterval) -> Offset {
        let elapsed = max(0, now - start)
        let points = [Offset()] + Self.beats + [Offset()]
        var segmentStart: CFTimeInterval = 0
        for index in 0 ..< points.count - 1 {
            let length = index == points.count - 2 ? Self.settle : Self.beat
            if elapsed < segmentStart + length {
                let t = Float(smoothstep((elapsed - segmentStart) / length))
                let from = points[index], to = points[index + 1]
                return Offset(
                    x: from.x + (to.x - from.x) * t,
                    roll: from.roll + (to.roll - from.roll) * t,
                    yaw: from.yaw + (to.yaw - from.yaw) * t
                )
            }
            segmentStart += length
        }
        return Offset()
    }

    private func smoothstep(_ t: Double) -> Double {
        let clamped = min(max(t, 0), 1)
        return clamped * clamped * (3 - 2 * clamped)
    }
}
