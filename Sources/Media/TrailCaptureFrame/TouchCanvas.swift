import Foundation

/// Where a touch is drawn (`TouchTrail.draw`): CoreGraphics on Apple platforms, cairo on Linux. The
/// drawing is the same everywhere; a canvas only paints. `Color` is the host's own color, so the Mac
/// keeps its accent exactly as it gives it.
public protocol TouchCanvas {
    associatedtype Color

    /// `base` with its opacity multiplied by `alpha`.
    func color(_ base: Color, alpha: Double) -> Color
    /// A gray (0 black, 1 white) with `alpha`.
    func gray(_ white: Double, alpha: Double) -> Color

    func saveState()
    func restoreState()
    /// Prepends the affine transform (x' = a·x + c·y + tx, y' = b·x + d·y + ty).
    func concatenate(a: Double, b: Double, c: Double, d: Double, tx: Double, ty: Double)

    func fillEllipse(in rect: CGRect, color: Color)
    func strokeEllipse(in rect: CGRect, color: Color, lineWidth: Double)
    /// A stroke over a soft shadow of `shadowBlur` (the halo around a ring).
    func strokeEllipse(in rect: CGRect, color: Color, lineWidth: Double, shadowBlur: Double, shadowColor: Color)
    /// The polygons as one path, filled once (no seam where they touch).
    func fillPolygons(_ polygons: [[CGPoint]], color: Color)
}

/// A touch to draw on a recorded frame, rebuilt from its action: the trail, the moment it is drawn
/// at (seconds since the finger went down), and the clockwise quarter turns that brought the frame
/// upright when it was recorded.
public struct CaptureTouchMoment: Sendable {
    public let trail: TouchTrail
    public let time: TimeInterval
    public let uprightQuarterTurns: Int

    /// The trail's points in the frame's native buffer (`width`×`height` pixels, y down).
    public func place(_ point: CGPoint, width: Double, height: Double) -> CGPoint {
        let native = CaptureFrameGeometry.native(x: point.x, y: point.y, undoing: uprightQuarterTurns)
        return CGPoint(x: native.x * width, y: native.y * height)
    }
}

extension CaptureAction {
    /// The recorded points as a touch path (`TouchTrail.replaying`).
    public var touchPath: [TouchTrail.PathPoint] {
        points.map { TouchTrail.PathPoint(point: CGPoint(x: $0.x, y: $0.y), seconds: Double($0.ms) / 1000) }
    }
}

extension TouchTrail {
    /// The touches showing `t` nanoseconds into a video, rebuilt from each action's recorded path as
    /// the mirror drew it live: the trail behind the finger, then the lift. `upright` is the turn in
    /// force when an action started.
    public static func moments(
        of actions: [CaptureAction],
        at t: UInt64,
        upright: (UInt64) -> Int
    ) -> [CaptureTouchMoment] {
        let tail = UInt64(tailSeconds * 1e9)
        return actions.compactMap { action -> CaptureTouchMoment? in
            guard !action.points.isEmpty, t >= action.t, t <= action.t + action.lengthNanoseconds + tail else { return nil }
            let seconds = Double(t - action.t) / 1e9
            let trail = replaying(action.touchPath, duration: Double(action.durationMilliseconds) / 1000, at: seconds)
            return CaptureTouchMoment(trail: trail, time: seconds, uprightQuarterTurns: upright(action.t))
        }
    }
}
