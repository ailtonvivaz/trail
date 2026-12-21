import CoreGraphics
import Foundation

/// A touch to draw on a frame: the trail, the moment it is drawn at, and the clockwise quarter
/// turns that brought the frame upright when it was recorded (0 for a frame already upright).
public struct TouchTrailMoment: Equatable, Sendable {
    public var trail: TouchTrail
    public var time: TimeInterval
    public var uprightQuarterTurns: Int
    /// Whether the ring under the finger is drawn: off for a live mirror whose pointer is that
    /// ring (the 3D screen); captures and exports keep it.
    public var drawsRing: Bool
    /// Its own color (another client's touch on the mirror); nil takes the surface's.
    public var color: CGColor?

    public init(
        trail: TouchTrail,
        time: TimeInterval,
        uprightQuarterTurns: Int = 0,
        drawsRing: Bool = true,
        color: CGColor? = nil
    ) {
        self.trail = trail
        self.time = time
        self.uprightQuarterTurns = uprightQuarterTurns
        self.drawsRing = drawsRing
        self.color = color
    }

    /// Draws it into a frame's buffer `width` x `height` pixels, laid out y down in `context`.
    public func draw(in context: CGContext, width: Double, height: Double, color: CGColor) {
        trail.draw(in: context, at: time, color: self.color ?? color, drawsRing: drawsRing) { point in
            let native = FramedVideoExporter.native(x: point.x, y: point.y, undoing: uprightQuarterTurns)
            return CGPoint(x: native.x * width, y: native.y * height)
        }
    }
}

extension VideoTimeline {
    /// The touches showing `t` nanoseconds into the video, rebuilt from each action's recorded
    /// path as the mirror drew it live: the trail behind the finger, then the lift. A double tap
    /// is two taps, the second `TouchTrail.doubleTapGapSeconds` after the first.
    public func touchTrails(at t: UInt64) -> [TouchTrailMoment] {
        let tail = UInt64(TouchTrail.tailSeconds * 1e9)
        return actions.flatMap { action -> [TouchTrailMoment] in
            guard !action.points.isEmpty else { return [] }
            return action.fingerStarts.compactMap { start -> TouchTrailMoment? in
                let down = action.t + start
                guard t >= down, t <= down + action.lengthNanoseconds + tail else { return nil }
                let seconds = Double(t - down) / 1e9
                let trail = TouchTrail.replaying(
                    action.touchPath,
                    duration: Double(action.durationMilliseconds) / 1000,
                    at: seconds
                )
                return TouchTrailMoment(trail: trail, time: seconds, uprightQuarterTurns: uprightQuarterTurns(at: action.t))
            }
        }
    }
}
