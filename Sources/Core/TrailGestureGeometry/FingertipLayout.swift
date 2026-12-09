import Foundation

/// Where N fingers land when a gesture puts them down "together": the way a hand does it, not a
/// ruler-straight row. The one layout for every caller — the CLI/MCP `tap`/`swipe --fingers` (core)
/// and the Desktop's ⌥ + 2…5 on the mirror — so a gesture looks and lands the same from any of them.
///
/// Modeled on a drawing of a real hand: two fingers side by side; three
/// and four on an arc, the middle ones higher (the middle finger is the longest); five adds the
/// thumb below. Offsets are centered on their centroid, so the point a caller names is the
/// middle of the hand.
public enum FingertipLayout {
    /// Distance between neighbouring fingertips, in screen widths (about 40 pt on a phone).
    public static let spacing = 0.1

    public static let fingerRange = 1 ... 5

    /// The fingertips' offsets from their centroid, in screen widths on both axes (y down): a
    /// caller converts y to screen heights with the screen's aspect (width / height).
    public static func offsets(fingers: Int) -> [(dx: Double, dy: Double)] {
        let units: [(Double, Double)] = switch fingers {
        case ...1: [(0, 0)]
        case 2: [(0.5, 0), (-0.5, 0)]
        case 3: [(-1, 0.2), (0, -0.3), (1, 0.1)]
        case 4: [(-1.5, 0.45), (-0.55, -0.25), (0.6, -0.5), (1.45, 0.3)]
        default: [(-1.3, 0.06), (-0.43, -0.68), (0.73, -1.07), (1.31, -0.1), (-0.31, 1.79)]
        }
        return units.map { (dx: $0.0 * spacing, dy: $0.1 * spacing) }
    }

    /// The hand's offsets scaled so the fingertips' mean distance from their centroid is `radius`
    /// (screen widths), then turned `turn` radians clockwise on screen (y down): the shape a pinch or a
    /// rotation spreads, closes and turns, like a hand does. Two fingers are a horizontal pair, finger 0 on the right.
    public static func hand(fingers: Int, radius: Double, turn: Double) -> [(dx: Double, dy: Double)] {
        let base = offsets(fingers: max(2, fingers))
        let mean = base.map { ($0.dx * $0.dx + $0.dy * $0.dy).squareRoot() }.reduce(0, +) / Double(base.count)
        let k = mean > 0 ? radius / mean : 0
        let c = cos(turn), s = sin(turn)
        return base.map { (dx: ($0.dx * c - $0.dy * s) * k, dy: ($0.dx * s + $0.dy * c) * k) }
    }

    /// The fingertips around `center` on a normalized screen (0…1 both ways) whose width is `aspect`
    /// heights. Points may fall off the screen; the caller decides whether that is an error (core)
    /// or a clamp (a live mirror).
    public static func points(fingers: Int, aroundX x: Double, y: Double, aspect: Double) -> [(x: Double, y: Double)] {
        offsets(fingers: fingers).map { (x: x + $0.dx, y: y + $0.dy * aspect) }
    }
}
