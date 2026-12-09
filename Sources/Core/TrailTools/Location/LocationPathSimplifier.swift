import Foundation
import TrailLogging

private let simplifierLogger = TrailLogger(.tools, "location")

/// Douglas-Peucker on local metres: keeps the shape of a road (what the map draws and the device
/// follows) with far fewer points than a resolver packs into its bends.
public enum LocationPathSimplifier {
    private static let metersPerDegree = 6_371_008.8 * .pi / 180
    private static let maximumDoublings = 40

    /// Endpoints are always kept. Starts at `toleranceMeters` and doubles it until the result has at
    /// most `maximumPoints` points. Fewer than three points come back unchanged.
    public static func simplified(
        _ points: [LocationCoordinates],
        toleranceMeters: Double = 2,
        maximumPoints: Int = LocationPlacesLimits.maximumPointsPerTripPath
    ) -> [LocationCoordinates] {
        guard points.count > 2 else { return points }
        let limit = max(2, maximumPoints)
        let local = project(points)
        var tolerance = max(0.001, toleranceMeters)
        for _ in 0 ... maximumDoublings {
            let kept = keptIndices(local, tolerance: tolerance)
            if kept.count <= limit {
                return kept.map { points[$0] }
            }
            tolerance *= 2
        }
        // Unreachable in practice (the tolerance outgrows the planet); never exceed the cap anyway.
        simplifierLogger.debug(
            "Simplifier fell back to uniform decimation points=\(points.count, privacy: .public) limit=\(limit, privacy: .public)"
        )
        let step = Double(points.count - 1) / Double(limit - 1)
        return (0 ..< limit).map { points[min(points.count - 1, Int((Double($0) * step).rounded()))] }
    }

    /// Equirectangular projection around the first point.
    private static func project(_ points: [LocationCoordinates]) -> [(x: Double, y: Double)] {
        let origin = points[0]
        let scale = cos(origin.latitude * .pi / 180)
        return points.map {
            (
                x: ($0.longitude - origin.longitude) * scale * metersPerDegree,
                y: ($0.latitude - origin.latitude) * metersPerDegree
            )
        }
    }

    /// Iterative (a long road must not recurse thousands of frames deep).
    private static func keptIndices(_ p: [(x: Double, y: Double)], tolerance: Double) -> [Int] {
        var keep = [Bool](repeating: false, count: p.count)
        keep[0] = true
        keep[p.count - 1] = true
        var stack = [(0, p.count - 1)]
        while let (first, last) = stack.popLast() {
            guard last - first > 1 else { continue }
            var farthest = 0.0
            var farthestIndex = -1
            for index in (first + 1) ..< last {
                let offset = distance(p[index], toSegment: p[first], p[last])
                if offset > farthest {
                    farthest = offset
                    farthestIndex = index
                }
            }
            if farthestIndex >= 0, farthest > tolerance {
                keep[farthestIndex] = true
                stack.append((first, farthestIndex))
                stack.append((farthestIndex, last))
            }
        }
        return keep.indices.filter { keep[$0] }
    }

    private static func distance(
        _ point: (x: Double, y: Double),
        toSegment a: (x: Double, y: Double),
        _ b: (x: Double, y: Double)
    ) -> Double {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else {
            return hypot(point.x - a.x, point.y - a.y)
        }
        let t = max(0, min(1, ((point.x - a.x) * dx + (point.y - a.y) * dy) / lengthSquared))
        return hypot(point.x - (a.x + t * dx), point.y - (a.y + t * dy))
    }
}
