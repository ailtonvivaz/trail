import CoreGraphics
import Foundation

/// The turning half's free edge, in texture points (top-left origin): the inner screen's side
/// middle and two points down it, and the cover's side middle on the same edge.
struct FoldFreeEdge: Equatable, Sendable {
    let middle: CGPoint
    let start: CGPoint
    let end: CGPoint
    let cover: CGPoint
    /// How far the body reaches past each screen's edge, in scene units, across the half.
    let innerFrame: Float
    let coverFrame: Float
}

/// Where the free edge of the turning half is drawn, in the 3D view's points.
public struct FoldEdgeGrip: Equatable, Sendable {
    /// The inner screen's edge middle: what a drag carries under the pointer.
    public var edge: CGPoint
    /// Where the grip's center rides, just past the edge, and the way down the edge.
    public var anchor: CGPoint
    public var along: CGVector
    /// From the hinge toward the right half (the one the fold clip holds still), on screen.
    public var rightHalf: CGVector

    public init(edge: CGPoint, anchor: CGPoint, along: CGVector, rightHalf: CGVector) {
        self.edge = edge
        self.anchor = anchor
        self.along = along
        self.rightHalf = rightHalf
    }
}

/// A drag of the grip: the free edge's view point at every whole hinge degree (index = degree),
/// where and at what angle it was grabbed, and the angle the drag is at.
public struct FoldEdgeDrag: Sendable {
    public let start: CGPoint
    public let samples: [CGPoint?]
    public let startAngle: Double
    public private(set) var angle: Double
    /// The edge's whole path, shut to flat, in points: the pull that takes the hinge across.
    private let pathLength: CGFloat
    /// How far the pointer has gone the way the edge opens, at the last move.
    private var pulled: CGFloat = 0

    public init(start: CGPoint, samples: [CGPoint?], angle: Double) {
        self.start = start
        self.samples = samples
        startAngle = angle
        self.angle = angle
        let points = samples.compactMap { $0 }
        pathLength = zip(points, points.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
    }

    /// How far one move may take the hinge along the edge's path: the edge never leaps to a far
    /// angle that happens to put it in the same spot (it crosses the device's face on the way).
    public static let reach = 30.0
    /// Points of pointer distance one degree costs, only to break near-ties where the edge
    /// barely moves (toward the camera near shut and flat).
    public static let toll = 0.05
    /// Within this distance of the edge's path the edge follows the pointer exactly; past it,
    /// over `blend` more points, the hinge goes over to following how far the pointer went the
    /// way the edge opens (shut to flat), so a pull past where the edge can go still opens or
    /// closes the device all the way. The model is refitted at each angle, so in a narrow view
    /// the edge reaches out and comes back as the device grows: its path cannot cover the drag.
    public static let followsWithin: CGFloat = 24
    public static let blend: CGFloat = 48

    /// Moves the drag to the pointer at `target` and returns the hinge angle. Pulling the way
    /// the edge opens never closes the hinge, and pushing back never opens it: past the end the
    /// edge's path turns back (the refitted device shrinks), and following it there would hand
    /// back the angle the pull just gained.
    public mutating func move(to target: CGPoint) -> Double {
        let (direct, distance) = nearest(target)
        var next = direct
        if let shut = samples.first ?? nil, let flat = samples.last ?? nil {
            let way = CGVector(dx: flat.x - shut.x, dy: flat.y - shut.y)
            let length = hypot(way.dx, way.dy)
            if length > 1, pathLength > 1 {
                let pull = ((target.x - start.x) * way.dx + (target.y - start.y) * way.dy) / length
                let steady = min(max(startAngle + Double(pull / pathLength) * 180, 0), 180)
                let weight = Double(min(max((distance - Self.followsWithin) / Self.blend, 0), 1))
                next = direct + (steady - direct) * weight
                if pull > pulled { next = max(next, angle) } else if pull < pulled { next = min(next, angle) }
                pulled = pull
            }
        }
        angle = next
        return next
    }

    /// The angle within `reach` whose edge lands nearest `target` (plus the toll for each degree
    /// away from the current angle), and how far that edge is from it; between whole degrees the
    /// edge is a straight segment.
    private func nearest(_ target: CGPoint) -> (angle: Double, distance: CGFloat) {
        var best = angle
        var bestCost = Double.infinity
        var bestDistance = CGFloat.infinity
        let low = max(Int((angle - Self.reach).rounded(.down)), 0)
        let high = min(Int((angle + Self.reach).rounded(.up)), samples.count - 1)
        guard low < high else { return (angle, 0) }
        for degree in low ..< high {
            guard let a = samples[degree], let b = samples[degree + 1] else { continue }
            let segment = CGVector(dx: b.x - a.x, dy: b.y - a.y)
            let lengthSquared = segment.dx * segment.dx + segment.dy * segment.dy
            let t = lengthSquared > 0
                ? min(max(((target.x - a.x) * segment.dx + (target.y - a.y) * segment.dy) / lengthSquared, 0), 1)
                : 0
            let candidate = Double(degree) + t
            let distance = hypot(a.x + segment.dx * t - target.x, a.y + segment.dy * t - target.y)
            let cost = Double(distance) + Self.toll * abs(candidate - angle)
            if cost < bestCost {
                best = candidate
                bestCost = cost
                bestDistance = distance
            }
        }
        return (best, bestDistance.isFinite ? bestDistance : 0)
    }
}
