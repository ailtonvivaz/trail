//! Geometry shared by the three output formats. A subpath keeps its original segment
//! boundaries so every weight of an SF Symbol has corresponding control points.

use crate::Result;
pub(crate) use kurbo::Point as P;
use kurbo::{BezPath, Rect, Shape};

mod stroke;
pub(crate) use stroke::{Guide, stroke};

#[cfg(test)]
mod tests;

#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) enum Segment {
    Line(P, P),
    Curve(P, P, P, P),
}

impl Segment {
    pub(crate) fn start(self) -> P {
        match self {
            Self::Line(p, _) | Self::Curve(p, ..) => p,
        }
    }

    pub(crate) fn end(self) -> P {
        match self {
            Self::Line(_, p) | Self::Curve(.., p) => p,
        }
    }

    pub(crate) fn reversed(self) -> Self {
        match self {
            Self::Line(a, b) => Self::Line(b, a),
            Self::Curve(a, b, c, d) => Self::Curve(d, c, b, a),
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Subpath {
    pub(crate) segments: Vec<Segment>,
    pub(crate) closed: bool,
}

impl Subpath {
    pub(crate) fn reversed(&self) -> Self {
        Self { segments: self.segments.iter().rev().map(|s| s.reversed()).collect(), closed: self.closed }
    }

    /// The signed area of a fill, including the implicit edge back to the starting point.
    pub(crate) fn area(&self) -> f64 {
        fn cross(a: P, b: P) -> f64 {
            a.x * b.y - a.y * b.x
        }
        let mut sum = 0.0;
        for &segment in &self.segments {
            sum += match segment {
                Segment::Line(a, b) => cross(a, b) / 2.0,
                Segment::Curve(a, b, c, d) => {
                    (6.0 * cross(a, b)
                        + 3.0 * cross(a, c)
                        + cross(a, d)
                        + 3.0 * cross(b, c)
                        + 3.0 * cross(b, d)
                        + 6.0 * cross(c, d))
                        / 20.0
                }
            };
        }
        if let (Some(first), Some(last)) = (self.segments.first(), self.segments.last()) {
            sum += cross(last.end(), first.start()) / 2.0;
        }
        sum
    }
}

pub(crate) type Outline = Vec<Subpath>;

pub(crate) fn bezier(path: &[Subpath]) -> BezPath {
    let mut result = BezPath::new();
    for subpath in path {
        let Some(first) = subpath.segments.first() else { continue };
        result.move_to(first.start());
        for &segment in &subpath.segments {
            match segment {
                Segment::Line(_, b) => result.line_to(b),
                Segment::Curve(_, b, c, d) => result.curve_to(b, c, d),
            }
        }
        if subpath.closed {
            result.close_path();
        }
    }
    result
}

pub(crate) fn bounds(path: &[Subpath]) -> Rect {
    bezier(path).bounding_box()
}

/// Interpolate or extrapolate the control points of drawings with a shared topology.
pub(crate) fn mix(a: &[Subpath], b: &[Subpath], amount: f64) -> Result<Outline> {
    const MISMATCH: &str = "its weights have different points";
    if a.len() != b.len() {
        return Err(MISMATCH.into());
    }
    let point = |p: P, q: P| p + (q - p) * amount;
    let mut result = Vec::with_capacity(a.len());
    for (s, t) in a.iter().zip(b) {
        if s.closed != t.closed || s.segments.len() != t.segments.len() {
            return Err(MISMATCH.into());
        }
        let mut segments = Vec::with_capacity(s.segments.len());
        for (&x, &y) in s.segments.iter().zip(&t.segments) {
            segments.push(match (x, y) {
                (Segment::Line(a, b), Segment::Line(e, f)) => Segment::Line(point(a, e), point(b, f)),
                (Segment::Curve(a, b, c, d), Segment::Curve(e, f, g, h)) => {
                    Segment::Curve(point(a, e), point(b, f), point(c, g), point(d, h))
                }
                _ => return Err(MISMATCH.into()),
            });
        }
        result.push(Subpath { segments, closed: s.closed });
    }
    Ok(result)
}

/// Turn the whole region together so overlapping fills add up without closing their holes.
pub(crate) fn oriented(path: Outline) -> Outline {
    if path.iter().map(Subpath::area).sum::<f64>() < 0.0 { path.iter().map(Subpath::reversed).collect() } else { path }
}

/// Convert an even-odd fill to a nonzero fill by alternating the winding at each depth.
pub(crate) fn nonzero(path: Outline) -> Outline {
    let contours: Vec<_> = path
        .iter()
        .map(|s| {
            let mut contour = bezier(std::slice::from_ref(s));
            if !s.closed && !s.segments.is_empty() {
                // Filling an open subpath includes the edge that closes it.
                contour.close_path();
            }
            contour
        })
        .collect();
    path.into_iter()
        .enumerate()
        .map(|(i, subpath)| {
            let Some(first) = subpath.segments.first() else { return subpath };
            let depth =
                contours.iter().enumerate().filter(|(j, contour)| *j != i && contour.contains(first.start())).count();
            if (subpath.area() > 0.0) == depth.is_multiple_of(2) { subpath } else { subpath.reversed() }
        })
        .collect()
}

pub(crate) fn scaled(path: &[Subpath], k: f64, center: Option<P>) -> Outline {
    let center = center.unwrap_or_else(|| bounds(path).center());
    let scale = |p: P| center + (p - center) * k;
    path.iter()
        .map(|subpath| {
            let segments = subpath
                .segments
                .iter()
                .map(|&segment| match segment {
                    Segment::Line(a, b) => Segment::Line(scale(a), scale(b)),
                    Segment::Curve(a, b, c, d) => Segment::Curve(scale(a), scale(b), scale(c), scale(d)),
                })
                .collect();
            Subpath { segments, closed: subpath.closed }
        })
        .collect()
}
