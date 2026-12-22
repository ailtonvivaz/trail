//! Drawing a [`TouchTrail`], and the curve its ribbon follows.

use std::f64::consts::PI;

use objc2_core_foundation::{CGAffineTransform, CGPoint, CGRect, CGSize};

use crate::native::{Bitmap, Color, Path};
use crate::touch_trail::{TouchSample, TouchTrail};

fn point(x: f64, y: f64) -> CGPoint {
    CGPoint { x, y }
}

fn square(center: CGPoint, side: f64) -> CGRect {
    CGRect { origin: point(center.x - side / 2.0, center.y - side / 2.0), size: CGSize { width: side, height: side } }
}

fn inset(rect: CGRect, by: f64) -> CGRect {
    CGRect {
        origin: point(rect.origin.x + by, rect.origin.y + by),
        size: CGSize { width: rect.size.width - 2.0 * by, height: rect.size.height - 2.0 * by },
    }
}

impl TouchTrail {
    /// Draws the touch as it is at `time` into `bitmap`. `place` maps an upright normalized point
    /// to the bitmap's user space (the screen's rotation and size): the trail is drawn upright
    /// through it, so it turns with the screen. `reduce_motion` keeps the tap's ripple from
    /// growing. `draws_ring` false leaves out the ring under the finger, for a surface whose
    /// pointer is that ring; captures always draw it.
    #[allow(clippy::too_many_arguments)]
    pub fn draw(
        &self,
        bitmap: &Bitmap,
        time: f64,
        color: &Color,
        reduce_motion: bool,
        draws_ring: bool,
        place: impl Fn(CGPoint) -> CGPoint,
    ) {
        let Some(head) = self.samples.last() else { return };
        let origin = place(point(0.0, 0.0));
        let along_x = place(point(1.0, 0.0));
        let along_y = place(point(0.0, 1.0));
        let width = (along_x.x - origin.x).hypot(along_x.y - origin.y);
        let height = (along_y.x - origin.x).hypot(along_y.y - origin.y);
        if !(width > 0.0 && height > 0.0) {
            return;
        }
        bitmap.saved(|| {
            // Upright pixels (y down) to the context: rotation and scale only, so circles stay round.
            bitmap.concat(CGAffineTransform {
                a: (along_x.x - origin.x) / width,
                b: (along_x.y - origin.y) / width,
                c: (along_y.x - origin.x) / height,
                d: (along_y.y - origin.y) / height,
                tx: origin.x,
                ty: origin.y,
            });
            let size = CGSize { width, height };
            let unit = Self::unit(width, height);
            let paint = |alpha: f64| color.faded(alpha);
            let head_point = point(head.point.x * width, head.point.y * height);
            let lifted = self.lift_time.map(|lift| time - lift);

            if self.is_tap
                && let Some(lifted) = lifted
            {
                if lifted > Self::RIPPLE_SECONDS {
                    return;
                }
                let progress = (lifted / Self::RIPPLE_SECONDS).clamp(0.0, 1.0);
                let eased = 1.0 - (1.0 - progress).powi(3);
                let d = 22.0 * (if reduce_motion { 1.0 } else { 0.7 + 1.8 * eased }) * unit;
                let ripple = square(head_point, d);
                draw_halo(bitmap, inset(ripple, -1.25 * unit), unit, 1.0 - eased);
                bitmap.set_stroke(&paint(0.95 * (1.0 - eased)));
                bitmap.set_line_width(2.5 * unit);
                bitmap.stroke_ellipse(ripple);
                return;
            }

            self.draw_ribbon(bitmap, size, unit, time, &paint);

            if !draws_ring {
                return;
            }
            let ring_alpha = lifted.map_or(1.0, |lifted| (1.0 - lifted / Self::LIFT_SECONDS).max(0.0));
            if ring_alpha <= 0.0 {
                return;
            }
            let rect = square(head_point, Self::RING_DIAMETER * unit);
            draw_halo(bitmap, rect, unit, ring_alpha);
            bitmap.set_fill(&paint(0.3 * ring_alpha));
            bitmap.fill_ellipse(rect);
            bitmap.set_stroke(&paint(ring_alpha));
            bitmap.set_line_width(2.0 * unit);
            bitmap.stroke_ellipse(inset(rect, unit));
        });
    }

    /// A ribbon from the head back to where the lifetime runs out: wide and solid at the finger,
    /// down to a point at the tail like a long triangle (narrowing with age and along its length),
    /// with a round cap at the head. Its quads go into a few opacity bands, one path and one fill
    /// each: a handful of draws, and no seam between quads.
    fn draw_ribbon(&self, bitmap: &Bitmap, size: CGSize, unit: f64, time: f64, paint: &dyn Fn(f64) -> Color) {
        const BANDS: usize = 16;
        let pixels: Vec<TouchSample> = self
            .samples
            .iter()
            .map(|sample| TouchSample {
                point: point(sample.point.x * size.width, sample.point.y * size.height),
                time: sample.time,
            })
            .collect();
        let curve = smoothed(&pixels, Self::SPACING * unit, Self::STEP * unit);
        if curve.len() <= 1 {
            return;
        }
        // How far along the ribbon each point lies, from the tail (0) to the finger (1): the width
        // tapers with it as well as with age, so the tail always ends in a point, even before its
        // oldest point has aged (the first moments of a drag).
        let mut along = vec![0.0];
        for pair in curve.windows(2) {
            let (a, b) = (pair[0].point, pair[1].point);
            let so_far = along.last().copied().unwrap_or(0.0);
            along.push(so_far + (b.x - a.x).hypot(b.y - a.y));
        }
        let length = along.last().copied().unwrap_or(0.0).max(0.0001);

        let edges = |index: usize| -> (CGPoint, CGPoint, f64) {
            let p = curve[index].point;
            let a = curve[index.saturating_sub(1)].point;
            let b = curve[(curve.len() - 1).min(index + 1)].point;
            let (mut dx, mut dy) = (b.x - a.x, b.y - a.y);
            let step = dx.hypot(dy).max(0.0001);
            dx /= step;
            dy /= step;
            let age = (1.0 - (time - curve[index].time) / Self::LIFETIME).clamp(0.0, 1.0);
            let strength = age.min(along[index] / length);
            let half = Self::HEAD_WIDTH * unit * strength / 2.0;
            (point(p.x - dy * half, p.y + dx * half), point(p.x + dy * half, p.y - dx * half), strength)
        };
        // The width carries the age; the opacity only softens it.
        let alpha = |strength: f64| 0.9 * strength.sqrt();

        let paths: Vec<Path> = (0..BANDS).map(|_| Path::new()).collect();
        let mut used = [false; BANDS];
        let mut previous = edges(0);
        for index in 1..curve.len() {
            let next = edges(index);
            let strength = (previous.2 + next.2) / 2.0;
            if strength > 0.001 {
                let band = (BANDS - 1).min((strength * BANDS as f64) as usize);
                paths[band].add_polygon(&[previous.0, next.0, next.1, previous.1]);
                used[band] = true;
            }
            previous = next;
        }
        for (band, path) in paths.iter().enumerate() {
            if !used[band] {
                continue;
            }
            bitmap.set_fill(&paint(alpha((band as f64 + 0.5) / BANDS as f64)));
            bitmap.fill_path(path);
        }

        // The round cap: only the half past the last edge, so it does not darken the ribbon.
        let head = curve[curve.len() - 1].point;
        let back = curve[curve.len() - 2].point;
        let radius = (previous.0.x - head.x).hypot(previous.0.y - head.y);
        if !(previous.2 > 0.001 && radius > 0.01) {
            return;
        }
        let forward = (head.y - back.y).atan2(head.x - back.x);
        let points: Vec<CGPoint> = (0..=16)
            .map(|step| {
                let angle = forward + PI / 2.0 - PI * f64::from(step) / 16.0;
                point(head.x + radius * angle.cos(), head.y + radius * angle.sin())
            })
            .collect();
        let cap = Path::new();
        cap.add_polygon(&points);
        bitmap.set_fill(&paint(alpha(previous.2)));
        bitmap.fill_path(&cap);
    }
}

/// A white hairline just outside a ring's edge over a soft shadow, as the system cursors and the
/// mirror's pointer have: the accent ring still reads on a screen of the same color, and stays
/// quiet everywhere else.
fn draw_halo(bitmap: &Bitmap, edge: CGRect, unit: f64, alpha: f64) {
    if alpha <= 0.0 {
        return;
    }
    let width = 0.75 * unit;
    bitmap.saved(|| {
        bitmap.set_shadow(1.5 * unit, &Color::gray(0.0, 0.35 * alpha));
        bitmap.set_stroke(&Color::gray(1.0, 0.4 * alpha));
        bitmap.set_line_width(width);
        bitmap.stroke_ellipse(inset(edge, -width / 2.0));
    });
}

/// The samples as one smooth curve, time interpolated with the position: the tremor dropped and
/// averaged out (the ends stay, so the head is still under the finger), corners cut, then a
/// centripetal Catmull-Rom (no loops or cusps where samples bunch up) cut into pieces about `step`
/// long, so a fast stretch is as round as a slow one.
pub(crate) fn smoothed(samples: &[TouchSample], spacing: f64, step: f64) -> Vec<TouchSample> {
    if samples.len() <= 2 {
        return samples.to_vec();
    }
    let points = chaikin(&averaged(&spaced(samples, spacing)));
    let mut out = vec![points[0]];
    for i in 0..points.len() - 1 {
        let (s0, s1, s2) = (points[i.saturating_sub(1)], points[i], points[i + 1]);
        let s3 = points[(points.len() - 1).min(i + 2)];
        let length = (s2.point.x - s1.point.x).hypot(s2.point.y - s1.point.y);
        let pieces = ((length / step).ceil() as usize).max(1);
        for piece in 1..=pieces {
            let u = piece as f64 / pieces as f64;
            out.push(TouchSample {
                point: centripetal(s0.point, s1.point, s2.point, s3.point, u),
                time: s1.time + (s2.time - s1.time) * u,
            });
        }
    }
    out
}

/// Drops samples closer than `spacing` to the last kept one; the last always stays.
fn spaced(samples: &[TouchSample], spacing: f64) -> Vec<TouchSample> {
    if samples.len() <= 2 {
        return samples.to_vec();
    }
    let distance = |a: CGPoint, b: CGPoint| (a.x - b.x).hypot(a.y - b.y);
    let mut out = vec![samples[0]];
    let mut last = samples[0].point;
    for sample in &samples[1..samples.len() - 1] {
        if distance(sample.point, last) >= spacing {
            out.push(*sample);
            last = sample.point;
        }
    }
    let head = samples[samples.len() - 1];
    if out.len() > 1 && distance(head.point, last) < spacing / 2.0 {
        out.pop();
    }
    out.push(head);
    out
}

/// A Gaussian average over the neighbours on each side, the window shrinking toward the ends so it
/// stays symmetric: the first and last sample keep their place.
fn averaged(samples: &[TouchSample]) -> Vec<TouchSample> {
    const REACH: usize = 4;
    if samples.len() <= 2 {
        return samples.to_vec();
    }
    let sigma = REACH as f64 / 2.0;
    (0..samples.len())
        .map(|i| {
            let k = REACH.min(i).min(samples.len() - 1 - i);
            let (mut x, mut y, mut total) = (0.0, 0.0, 0.0);
            for (index, sample) in samples.iter().enumerate().take(i + k + 1).skip(i - k) {
                let j = index as f64 - i as f64;
                let weight = (-(j * j) / (2.0 * sigma * sigma)).exp();
                x += sample.point.x * weight;
                y += sample.point.y * weight;
                total += weight;
            }
            TouchSample { point: point(x / total, y / total), time: samples[i].time }
        })
        .collect()
}

/// Chaikin corner cutting, keeping the first and last sample.
fn chaikin(samples: &[TouchSample]) -> Vec<TouchSample> {
    if samples.len() <= 2 {
        return samples.to_vec();
    }
    let mut out = vec![samples[0]];
    for i in 0..samples.len() - 1 {
        let (a, b) = (samples[i], samples[i + 1]);
        let mix = |f: f64| TouchSample {
            point: point(a.point.x + (b.point.x - a.point.x) * f, a.point.y + (b.point.y - a.point.y) * f),
            time: a.time + (b.time - a.time) * f,
        };
        if i > 0 {
            out.push(mix(0.25));
        }
        if i < samples.len() - 2 {
            out.push(mix(0.75));
        }
    }
    out.push(samples[samples.len() - 1]);
    out
}

/// Centripetal Catmull-Rom (Barry-Goldman) between `p1` and `p2` at `u` in 0...1.
fn centripetal(p0: CGPoint, p1: CGPoint, p2: CGPoint, p3: CGPoint, u: f64) -> CGPoint {
    let knot = |a: CGPoint, b: CGPoint| (b.x - a.x).hypot(b.y - a.y).sqrt().max(1e-4);
    let lerp = |a: CGPoint, b: CGPoint, ta: f64, tb: f64, t: f64| {
        let f = (t - ta) / (tb - ta);
        point(a.x + (b.x - a.x) * f, a.y + (b.y - a.y) * f)
    };
    let t1 = knot(p0, p1);
    let t2 = t1 + knot(p1, p2);
    let t3 = t2 + knot(p2, p3);
    let t = t1 + (t2 - t1) * u;
    let (a1, a2, a3) = (lerp(p0, p1, 0.0, t1, t), lerp(p1, p2, t1, t2, t), lerp(p2, p3, t2, t3, t));
    let (b1, b2) = (lerp(a1, a2, 0.0, t2, t), lerp(a2, a3, t1, t3, t));
    lerp(b1, b2, t1, t2, t)
}
