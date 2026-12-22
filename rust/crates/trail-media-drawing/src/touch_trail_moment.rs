//! The touches showing at an instant of a video.

use trail_daemon_services::DaemonCaptureColor;

use crate::native::{Bitmap, Color};
use crate::touch_trail::{TouchPathPoint, TouchTrail};
use crate::video_timeline::{VideoTimeline, VideoTimelineAction, native_point};

use objc2_core_foundation::CGPoint;

/// A touch to draw on a frame: the trail, the moment it is drawn at, and the clockwise quarter
/// turns that brought the frame upright when it was recorded (0 for a frame already upright).
#[derive(Debug, Clone, PartialEq)]
pub struct TouchTrailMoment {
    pub trail: TouchTrail,
    pub time: f64,
    pub upright_quarter_turns: i64,
    /// Whether the ring under the finger is drawn: off for a live mirror whose pointer is that
    /// ring; captures and exports keep it.
    pub draws_ring: bool,
    /// Its own color (another client's touch on the mirror); `None` takes the surface's.
    pub color: Option<DaemonCaptureColor>,
}

impl TouchTrailMoment {
    /// Draws it into a frame's buffer `width` × `height` pixels, laid out y down in `bitmap`.
    pub fn draw(&self, bitmap: &Bitmap, width: f64, height: f64, color: &Color) {
        let own = self.color.map(|color| Color::srgb(color.red, color.green, color.blue, 1.0));
        self.trail.draw(bitmap, self.time, own.as_ref().unwrap_or(color), false, self.draws_ring, |point| {
            let native = native_point(point.x, point.y, self.upright_quarter_turns);
            CGPoint { x: native.x * width, y: native.y * height }
        });
    }
}

impl VideoTimelineAction {
    /// From the finger going down to it lifting.
    pub fn length_nanoseconds(&self) -> u64 {
        self.duration_milliseconds.max(self.points.last().map_or(0, |point| point.ms)).saturating_mul(1_000_000)
    }

    /// When each finger of the action goes down, in nanoseconds after it starts: a double tap
    /// plays its path twice.
    pub fn finger_starts(&self) -> Vec<u64> {
        if self.name == "doubleTap" { vec![0, (TouchTrail::DOUBLE_TAP_GAP_SECONDS * 1e9) as u64] } else { vec![0] }
    }

    /// The recorded points as a touch path ([`TouchTrail::replaying`]).
    pub fn touch_path(&self) -> Vec<TouchPathPoint> {
        self.points
            .iter()
            .map(|point| TouchPathPoint {
                point: CGPoint { x: point.x, y: point.y },
                seconds: point.ms as f64 / 1000.0,
            })
            .collect()
    }
}

impl VideoTimeline {
    /// The touches showing `t` nanoseconds into the video, rebuilt from each action's recorded
    /// path as the mirror drew it live: the trail behind the finger, then the lift. A double tap is
    /// two taps, the second [`TouchTrail::DOUBLE_TAP_GAP_SECONDS`] after the first.
    pub fn touch_trails(&self, t: u64) -> Vec<TouchTrailMoment> {
        let tail = (TouchTrail::TAIL_SECONDS * 1e9) as u64;
        let mut moments = Vec::new();
        for action in self.actions.iter().filter(|action| !action.points.is_empty()) {
            for start in action.finger_starts() {
                let down = action.t.saturating_add(start);
                if t < down || t > down.saturating_add(action.length_nanoseconds()).saturating_add(tail) {
                    continue;
                }
                let seconds = (t - down) as f64 / 1e9;
                moments.push(TouchTrailMoment {
                    trail: TouchTrail::replaying(
                        &action.touch_path(),
                        action.duration_milliseconds as f64 / 1000.0,
                        seconds,
                    ),
                    time: seconds,
                    upright_quarter_turns: self.upright_quarter_turns(action.t),
                    draws_ring: true,
                    color: None,
                });
            }
        }
        moments
    }
}
