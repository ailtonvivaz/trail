//! Where N fingers land when a gesture puts them down "together": the way a hand does it, not a
//! ruler-straight row. The one layout for every caller (the CLI/MCP `tap`/`swipe --fingers` and
//! the Desktop's mirror), so a gesture looks and lands the same from any of them.
//!
//! Modeled on a drawing of a real hand: two fingers side by side; three and four on an arc, the
//! middle ones higher (the middle finger is the longest); five adds the thumb below. Offsets are
//! centered on their centroid, so the point a caller names is the middle of the hand.

/// Distance between neighbouring fingertips, in screen widths (about 40 pt on a phone).
pub const FINGERTIP_SPACING: f64 = 0.1;

/// The fingertips' offsets `(dx, dy)` from their centroid, in screen widths on both axes (y down):
/// a caller converts y to screen heights with the screen's aspect (width / height).
pub fn fingertip_offsets(fingers: usize) -> Vec<(f64, f64)> {
    let units: &[(f64, f64)] = match fingers {
        0 | 1 => &[(0.0, 0.0)],
        2 => &[(0.5, 0.0), (-0.5, 0.0)],
        3 => &[(-1.0, 0.2), (0.0, -0.3), (1.0, 0.1)],
        4 => &[(-1.5, 0.45), (-0.55, -0.25), (0.6, -0.5), (1.45, 0.3)],
        _ => &[
            (-1.3, 0.06),
            (-0.43, -0.68),
            (0.73, -1.07),
            (1.31, -0.1),
            (-0.31, 1.79),
        ],
    };
    units
        .iter()
        .map(|&(x, y)| (x * FINGERTIP_SPACING, y * FINGERTIP_SPACING))
        .collect()
}

/// The hand's offsets scaled so the fingertips' mean distance from their centroid is `radius`
/// (screen widths), then turned `turn` radians clockwise on screen (y down): the shape a pinch or a
/// rotation spreads, closes and turns, like a hand does. Two fingers are a horizontal pair, finger
/// 0 on the right.
pub fn fingertip_hand(fingers: usize, radius: f64, turn: f64) -> Vec<(f64, f64)> {
    let base = fingertip_offsets(fingers.max(2));
    let mean = base
        .iter()
        .map(|&(x, y)| (x * x + y * y).sqrt())
        .sum::<f64>()
        / base.len() as f64;
    let k = if mean > 0.0 { radius / mean } else { 0.0 };
    let (sine, cosine) = turn.sin_cos();
    base.into_iter()
        .map(|(x, y)| ((x * cosine - y * sine) * k, (x * sine + y * cosine) * k))
        .collect()
}

/// The fingertips around `(x, y)` on a normalized screen (0...1 both ways) whose width is `aspect`
/// heights. Points may fall off the screen; the caller decides whether that is an error or a clamp
/// (a live mirror).
pub fn fingertip_points(fingers: usize, x: f64, y: f64, aspect: f64) -> Vec<(f64, f64)> {
    fingertip_offsets(fingers)
        .into_iter()
        .map(|(dx, dy)| (x + dx, y + dy * aspect))
        .collect()
}
