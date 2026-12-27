//! A round stroke and the positions along its outline that the system follows
//! when drawing it. Subdivision and joins depend on the centerline alone.

use super::{Outline, P, Segment, Subpath, bounds};
use kurbo::Vec2;
use std::f64::consts::{FRAC_PI_2, PI};

/// Each side is encoded as the outline index plus a fraction of its length.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct Guide {
    pub(crate) kind: u8,
    pub(crate) progress: f64,
    pub(crate) left: f64,
    pub(crate) right: f64,
}

impl Guide {
    pub(crate) fn flipped(self) -> Self {
        let flip = |x: f64| x.floor() * 2.0 + 1.0 - x;
        Self { left: flip(self.left), right: flip(self.right), ..self }
    }
}

fn turn(a: Vec2, b: Vec2) -> f64 {
    a.cross(b).atan2(a.dot(b))
}

fn magnitude(v: Vec2) -> f64 {
    v.x.hypot(v.y)
}

impl Segment {
    fn length(self) -> f64 {
        let Self::Curve(a, b, c, d) = self else { return magnitude(self.end() - self.start()) };
        // A fixed sampling grid keeps animation progress consistent between weights.
        let mut last = a.to_vec2();
        let mut sum = 0.0;
        for i in 1..=16 {
            let t = f64::from(i) / 16.0;
            let u = 1.0 - t;
            let point = a.to_vec2() * (u * u * u)
                + b.to_vec2() * (3.0 * u * u * t)
                + c.to_vec2() * (3.0 * u * t * t)
                + d.to_vec2() * (t * t * t);
            sum += magnitude(point - last);
            last = point;
        }
        sum
    }

    fn tangents(self) -> (Vec2, Vec2) {
        fn unit(candidates: &[Vec2]) -> Vec2 {
            for &v in candidates {
                let length = magnitude(v);
                if length > 1e-6 {
                    return Vec2::new(v.x / length, v.y / length);
                }
            }
            Vec2::new(1.0, 0.0)
        }
        match self {
            Self::Line(a, b) => {
                let tangent = unit(&[b - a]);
                (tangent, tangent)
            }
            Self::Curve(a, b, c, d) => (unit(&[b - a, c - a, d - a]), unit(&[d - c, d - b, d - a])),
        }
    }

    /// One offset cubic can follow a turn of roughly a right angle in a single direction.
    fn pieces(self, out: &mut Vec<Self>, depth: u8) {
        if let Self::Curve(a, b, c, d) = self {
            let (start, end) = self.tangents();
            let chord = d - a;
            let (s0, s1) = (start.cross(chord), chord.cross(end));
            let small = magnitude(chord) * 0.02;
            let inflects = s0 * s1 < 0.0 && s0.abs() > small && s1.abs() > small;
            // A cusp can keep turning even after subdivision reaches the precision of the grid.
            if depth < 16 && (turn(start, end).abs() > 1.75 || inflects) {
                let (ab, bc, cd) = (a.midpoint(b), b.midpoint(c), c.midpoint(d));
                let (abc, bcd) = (ab.midpoint(bc), bc.midpoint(cd));
                let m = abc.midpoint(bcd);
                Self::Curve(a, ab, abc, m).pieces(out, depth + 1);
                Self::Curve(m, bcd, cd, d).pieces(out, depth + 1);
                return;
            }
            if chord.length_squared() == 0.0 {
                return;
            }
        }
        out.push(self);
    }
}

fn centerline(path: &Subpath) -> Vec<Segment> {
    let mut segments = Vec::new();
    let close = path
        .segments
        .last()
        .zip(path.segments.first())
        .filter(|_| path.closed)
        .map(|(last, first)| Segment::Line(last.end(), first.start()));
    for s in path.segments.iter().copied().chain(close) {
        if magnitude(s.end() - s.start()) > 1e-4 {
            s.pieces(&mut segments, 0);
        }
    }
    if path.closed && !segments.is_empty() {
        let mut top = 0;
        for i in 1..segments.len() {
            if segments[i].start().y < segments[top].start().y - 1e-6 {
                top = i;
            }
        }
        segments.rotate_left(top);
    }
    segments
}

/// The system twists a closed stroke that turns both ways or is very small.
/// In those cases draw an open stroke that finishes exactly where it starts.
fn draw_closed(path: &Subpath, segments: &[Segment]) -> bool {
    if !path.closed {
        return false;
    }
    let size = bounds(std::slice::from_ref(path));
    if size.width().max(size.height()) <= 6.0 {
        return false;
    }
    let mut positive = false;
    let mut negative = false;
    for (i, segment) in segments.iter().enumerate() {
        let (a, b) = segment.tangents();
        let next = segments[(i + 1) % segments.len()].tangents().0;
        for angle in [turn(a, b), turn(b, next)] {
            positive |= angle > 0.05;
            negative |= angle < -0.05;
        }
    }
    !(positive && negative)
}

fn normal(tangent: Vec2, radius: f64) -> Vec2 {
    Vec2::new(tangent.y * radius, -tangent.x * radius)
}

/// Round join or cap, split into at most quarter turns.
fn arc(center: P, tangent: Vec2, angle: f64, radius: f64) -> Vec<Segment> {
    let steps = ((angle.abs() / FRAC_PI_2 - 1e-3).ceil() as usize).max(1);
    let step = angle / steps as f64;
    let rotation = Vec2::new(step.cos(), step.sin());
    let handle = 4.0 / 3.0 * (step / 4.0).tan();
    let mut from = normal(tangent, radius);
    let mut out = Vec::with_capacity(steps);
    for _ in 0..steps {
        let to = from.rotate_scale(rotation);
        out.push(Segment::Curve(
            center + from,
            center + from + from.turn_90() * handle,
            center + to - to.turn_90() * handle,
            center + to,
        ));
        from = to;
    }
    out
}

/// Distances along the offset path to each segment's midpoint and the middle of the next join.
#[derive(Default)]
struct Side {
    segments: Vec<Segment>,
    length: f64,
    middles: Vec<f64>,
    ends: Vec<f64>,
}

impl Side {
    fn push(&mut self, segment: Segment) {
        self.length += segment.length();
        self.segments.push(segment);
    }

    fn offset(segments: &[Segment], closed: bool, radius: f64) -> Self {
        let mut side = Self::default();
        for (i, &segment) in segments.iter().enumerate() {
            let (start, end) = segment.tangents();
            let a = segment.start() + normal(start, radius);
            let vertex = segment.end();
            let b = vertex + normal(end, radius);
            let offset = match segment {
                Segment::Line(..) => Segment::Line(a, b),
                Segment::Curve(p0, p1, p2, p3) => {
                    let chord = p3 - p0;
                    let k = (b - a).dot(chord) / chord.length_squared();
                    Segment::Curve(a, a + (p1 - p0) * k, b + (p2 - p3) * k, b)
                }
            };
            let distance = offset.length();
            side.segments.push(offset);
            side.length += distance;
            side.middles.push(side.length - distance / 2.0);
            let before_join = side.length;
            if i + 1 < segments.len() || closed {
                let next = segments[(i + 1) % segments.len()].tangents().0;
                let angle = turn(end, next);
                if angle >= 0.02 {
                    for s in arc(vertex, end, angle, radius) {
                        side.push(s);
                    }
                } else if angle <= -0.02 {
                    side.push(Segment::Line(b, vertex));
                    side.push(Segment::Line(vertex, vertex + normal(next, radius)));
                }
            }
            side.ends.push((before_join + side.length) / 2.0);
        }
        side
    }
}

struct Track {
    index: usize,
    start: f64,
    seam: f64,
    total: f64,
}

impl Track {
    /// A closed outline starts halfway around so the first guide stays away from the seam.
    fn closed(mut segments: Vec<Segment>, total: f64, outline: &mut Outline) -> Self {
        let half = segments.len() / 2;
        let seam = segments[..half].iter().map(|s| s.length()).sum();
        segments.rotate_left(half);
        let track = Self { index: outline.len(), start: 0.0, seam, total };
        outline.push(Subpath { segments, closed: true });
        track
    }

    fn place(&self, distance: f64) -> f64 {
        let distance = self.start + distance - self.seam;
        let along = if distance < 0.0 { distance + self.total } else { distance };
        // An integer would refer to the next outline. A collapsed inner stroke stays at its start.
        let fraction = if self.total > 0.0 { along / self.total } else { 0.0 };
        self.index as f64 + fraction.clamp(0.0005, 0.9995)
    }
}

pub(crate) fn stroke(path: &[Subpath], width: f64) -> (Outline, Vec<Guide>) {
    let radius = width / 2.0;
    let mut outline = Outline::new();
    let mut guides = Vec::new();
    for subpath in path {
        let segments = centerline(subpath);
        let Some(&first) = segments.first() else { continue };
        let count = segments.len();
        let last = segments[count - 1];
        let closed = draw_closed(subpath, &segments);
        let back: Vec<_> = segments.iter().rev().map(|s| s.reversed()).collect();
        let left = Side::offset(&segments, closed, radius);
        let right = Side::offset(&back, closed, radius);
        let (outer, inner) = if closed {
            (
                Track::closed(left.segments, left.length, &mut outline),
                Track::closed(right.segments, right.length, &mut outline),
            )
        } else {
            let end_cap = arc(last.end(), last.tangents().1, PI, radius);
            let start_cap = arc(first.start(), back[count - 1].tangents().1, PI, radius);
            let cap: f64 = end_cap.iter().map(|s| s.length()).sum();
            let total = left.length + (right.length + 2.0 * cap);
            let index = outline.len();
            let mut border = left.segments;
            border.extend(end_cap);
            border.extend(right.segments);
            border.extend(start_cap);
            outline.push(Subpath { segments: border, closed: true });
            (Track { index, start: 0.0, seam: 0.0, total }, Track { index, start: left.length + cap, seam: 0.0, total })
        };

        let guide = |kind, progress, l, r| Guide { kind, progress, left: outer.place(l), right: inner.place(r) };
        let start = if closed { guide(4, 0.0, 0.0, 0.0) } else { guide(0, 0.0, 0.0, right.ends[count - 1]) };
        guides.push(start);
        let whole: f64 = segments.iter().map(|s| s.length()).sum();
        let mut walked = 0.0;
        for (i, &segment) in segments.iter().enumerate() {
            let length = segment.length();
            if matches!(segment, Segment::Curve(..)) {
                guides.push(guide(0, (walked + length / 2.0) / whole, left.middles[i], right.middles[count - 1 - i]));
            }
            walked += length;
            if i + 1 < count {
                guides.push(guide(0, walked / whole, left.ends[i], right.ends[count - 2 - i]));
            }
        }
        guides.push(if closed {
            Guide { kind: 0, progress: 1.0, ..start }
        } else {
            guide(0, 1.0, left.ends[count - 1], 0.0)
        });
    }
    (outline, guides)
}
