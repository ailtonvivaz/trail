import CoreGraphics
import Foundation
import simd

/// A perspective camera that never rotates: it looks down −z from `position`. With the screen
/// plane facing it at rest, the projection is an exact scale + offset, which is what lets the 3D
/// view hand over to the 2D mirror without a jump.
public struct FoldCamera: Hashable, Sendable {
    public static let verticalFieldOfViewDegrees: Float = 30

    public var position: SIMD3<Float>

    public static func focalLength(viewHeight: CGFloat) -> Float {
        Float(viewHeight) / 2 / tan(verticalFieldOfViewDegrees * .pi / 360)
    }

    /// The view point (top-left origin, view points) of a scene point in front of the camera.
    public func project(_ point: SIMD3<Float>, viewSize: CGSize) -> CGPoint? {
        let relative = point - position
        guard relative.z < 0 else { return nil }
        let focal = Self.focalLength(viewHeight: viewSize.height)
        return CGPoint(
            x: viewSize.width / 2 + CGFloat(focal * relative.x / -relative.z),
            y: viewSize.height / 2 - CGFloat(focal * relative.y / -relative.z)
        )
    }

    /// The scene ray through a view point.
    public func ray(through viewPoint: CGPoint, viewSize: CGSize) -> (origin: SIMD3<Float>, direction: SIMD3<Float>) {
        let focal = Self.focalLength(viewHeight: viewSize.height)
        let direction = simd_normalize(SIMD3<Float>(
            Float(viewPoint.x - viewSize.width / 2) / focal,
            Float(viewSize.height / 2 - viewPoint.y) / focal,
            -1
        ))
        return (position, direction)
    }

    /// The camera that fits `points` inside `contentRect` of the view (the view minus its
    /// content padding), with `margin` (a fraction of each side of that rect). The camera never
    /// rotates: the rect's half extents set the distance, solved in closed form so the widest
    /// point at its own depth just touches the margin, and a sideways shift puts the points'
    /// center on the rect's center. Outside the rect the model may still be drawn (behind the
    /// overlays). A pure function of the geometry and the layout, so it cannot drift; nil for
    /// degenerate or non-finite input.
    public static func fitting(
        points: [SIMD3<Float>],
        viewSize: CGSize,
        contentRect: CGRect? = nil,
        margin: Float = 0.04
    ) -> FoldCamera? {
        let rect = (contentRect ?? CGRect(origin: .zero, size: viewSize))
            .intersection(CGRect(origin: .zero, size: viewSize))
        guard !points.isEmpty, viewSize.width >= 1, viewSize.height >= 1,
              rect.width >= 1, rect.height >= 1,
              points.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })
        else { return nil }
        let lower = points.reduce(SIMD3<Float>(repeating: .greatestFiniteMagnitude)) { simd_min($0, $1) }
        let upper = points.reduce(SIMD3<Float>(repeating: -.greatestFiniteMagnitude)) { simd_max($0, $1) }
        let center = (lower + upper) / 2
        // The rect in tangent space of the full view (y up).
        let tanViewVertical = tan(verticalFieldOfViewDegrees * .pi / 360)
        let tanViewHorizontal = tanViewVertical * Float(viewSize.width / viewSize.height)
        let left = Float(2 * rect.minX / viewSize.width - 1) * tanViewHorizontal
        let right = Float(2 * rect.maxX / viewSize.width - 1) * tanViewHorizontal
        let top = Float(1 - 2 * rect.minY / viewSize.height) * tanViewVertical
        let bottom = Float(1 - 2 * rect.maxY / viewSize.height) * tanViewVertical
        let usable = max(1 - 2 * margin, 0.1)
        let tanHorizontal = (right - left) / 2 * usable
        let tanVertical = (top - bottom) / 2 * usable
        var distance = upper.z + 0.001
        for point in points {
            distance = max(
                distance,
                point.z + abs(point.x - center.x) / tanHorizontal,
                point.z + abs(point.y - center.y) / tanVertical
            )
        }
        guard distance.isFinite else { return nil }
        let depth = distance - center.z
        return FoldCamera(position: [
            center.x - (left + right) / 2 * depth,
            center.y - (top + bottom) / 2 * depth,
            distance,
        ])
    }

    public func interpolated(to target: FoldCamera, fraction: Double) -> FoldCamera {
        FoldCamera(position: position + (target.position - position) * Float(min(max(fraction, 0), 1)))
    }
}
