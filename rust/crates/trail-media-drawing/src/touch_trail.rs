//! A touch as Trail shows it over a screen, the same look in the mirrors and the exports: a trail
//! that thins and fades behind the finger (only its last [`TouchTrail::LIFETIME`] stays, so its
//! length reads as speed, its tail as direction and its fading as time), the ring under the finger,
//! and a ripple for a tap.
//!
//! Points are upright and normalized 0...1; times are seconds on any one clock. Sizes are in
//! screen points, a screen counting [`TouchTrail::SCREEN_LONG_SIDE_POINTS`] along its long side
//! ([`TouchTrail::unit`]), so the drawing keeps a finger's size on a phone and on a foldable's
//! nearly square inner panel alike, and looks the same at any resolution.

use objc2_core_foundation::CGPoint;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct TouchSample {
    pub point: CGPoint,
    pub time: f64,
}

/// A point of a touch's whole path, known before it is drawn: where the finger was `seconds` after
/// it went down.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct TouchPathPoint {
    pub point: CGPoint,
    pub seconds: f64,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct TouchTrail {
    pub(crate) samples: Vec<TouchSample>,
    pub(crate) lift_time: Option<f64>,
    pub(crate) is_tap: bool,
}

impl TouchTrail {
    /// A phone counts about 700 points along its long side. The long side, not the short one: a
    /// foldable's inner panel is nearly square, and its short side is twice a phone's.
    pub const SCREEN_LONG_SIDE_POINTS: f64 = 700.0;
    /// How long a point of the trail stays behind the finger.
    pub const LIFETIME: f64 = 0.3;
    pub const RING_DIAMETER: f64 = 18.0;
    pub const HEAD_WIDTH: f64 = 8.0;
    /// How long a tap's ripple grows.
    pub const RIPPLE_SECONDS: f64 = 0.5;
    /// How long the ring fades where a swipe lifted.
    pub const LIFT_SECONDS: f64 = 0.25;
    /// How long anything shows after the finger lifts.
    /// The longest of the three: the ripple.
    pub const TAIL_SECONDS: f64 = Self::RIPPLE_SECONDS;
    /// The second tap of a double tap, after the first: the mirror and the exports draw both.
    pub const DOUBLE_TAP_GAP_SECONDS: f64 = 0.15;
    /// A touch that stays within this normalized distance of where it went down is a tap.
    pub const TAP_DISTANCE: f64 = 0.01;
    /// Samples closer than this (screen points) to the last kept one are the mouse's tremor.
    pub(crate) const SPACING: f64 = 3.0;
    /// The trail's curve is cut into pieces about this long (screen points).
    pub(crate) const STEP: f64 = 1.5;

    /// Drawing points per screen unit for a screen `width`×`height` in any unit.
    pub fn unit(width: f64, height: f64) -> f64 {
        width.max(height) / Self::SCREEN_LONG_SIDE_POINTS
    }

    pub fn samples(&self) -> &[TouchSample] {
        &self.samples
    }

    /// When the finger lifted; `None` while it is down.
    pub fn lift_time(&self) -> Option<f64> {
        self.lift_time
    }

    /// A touch that barely moved: it shows as a ripple, not a trail.
    pub fn is_tap(&self) -> bool {
        self.is_tap
    }

    pub fn is_empty(&self) -> bool {
        self.samples.is_empty()
    }

    /// Whether anything still shows at `time`.
    pub fn is_visible(&self, time: f64) -> bool {
        if self.samples.is_empty() {
            return false;
        }
        self.lift_time.is_none_or(|lift| time - lift < Self::TAIL_SECONDS)
    }

    pub fn began(&mut self, point: CGPoint, time: f64) {
        self.samples = vec![TouchSample { point, time }];
        self.lift_time = None;
        self.is_tap = false;
    }

    pub fn moved(&mut self, point: CGPoint, time: f64) {
        if self.samples.is_empty() || self.lift_time.is_some() {
            return;
        }
        self.append(TouchSample { point, time });
    }

    pub fn ended(&mut self, point: CGPoint, time: f64) {
        let Some(start) = self.samples.first().copied() else { return };
        if self.lift_time.is_some() {
            return;
        }
        self.append(TouchSample { point, time });
        self.is_tap = self
            .samples
            .iter()
            .all(|sample| (sample.point.x - start.point.x).hypot(sample.point.y - start.point.y) < Self::TAP_DISTANCE);
        self.lift_time = Some(time);
    }

    pub fn clear(&mut self) {
        *self = Self::default();
    }

    fn append(&mut self, sample: TouchSample) {
        if let Some(last) = self.samples.last_mut()
            && last.point == sample.point
        {
            // A finger held still: the head keeps its time so the tail drains into it.
            last.time = sample.time;
            return;
        }
        self.samples.push(sample);
        // Only what can still show (the down point stays for the tap test while it is short).
        let cutoff = sample.time - Self::LIFETIME - 0.1;
        if let Some(first) = self.samples.iter().position(|sample| sample.time >= cutoff)
            && first > 1
        {
            self.samples.drain(..first - 1);
        }
    }

    /// From the finger going down to it lifting: the declared duration, or the last point's time
    /// when the path runs longer.
    pub fn length(path: &[TouchPathPoint], duration: f64) -> f64 {
        duration.max(path.last().map_or(0.0, |point| point.seconds))
    }

    /// Where the finger was `elapsed` seconds after it went down, between the path's points.
    pub fn point(path: &[TouchPathPoint], elapsed: f64) -> Option<CGPoint> {
        let first = path.first()?;
        let Some(next) = path.iter().position(|point| point.seconds > elapsed) else {
            return path.last().map(|point| point.point);
        };
        if next == 0 {
            return Some(first.point);
        }
        let (a, b) = (path[next - 1], path[next]);
        let f = (elapsed - a.seconds) / (b.seconds - a.seconds);
        Some(CGPoint { x: a.point.x + (b.point.x - a.point.x) * f, y: a.point.y + (b.point.y - a.point.y) * f })
    }

    /// A touch whose whole path is known (an action from the CLI or MCP, a recorded one) as it
    /// shows `elapsed` seconds after the finger went down, on a clock that starts at 0 then: the
    /// trail behind the finger up to `elapsed`, then the lift. Empty for an empty path.
    pub fn replaying(path: &[TouchPathPoint], duration: f64, elapsed: f64) -> Self {
        let mut trail = Self::default();
        let (Some(first), Some(last)) = (path.first(), path.last()) else { return trail };
        trail.began(first.point, 0.0);
        for recorded in &path[1..] {
            if recorded.seconds > elapsed {
                break;
            }
            trail.moved(recorded.point, recorded.seconds);
        }
        let length = Self::length(path, duration);
        if elapsed < length {
            // The finger between two points of the path.
            if let Some(point) = Self::point(path, elapsed) {
                trail.moved(point, elapsed);
            }
        } else {
            trail.ended(last.point, length);
        }
        trail
    }
}
