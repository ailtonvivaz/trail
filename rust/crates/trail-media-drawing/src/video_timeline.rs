//! A video's timeline as an export reads it: how the device was held, the turn that brings the lit
//! panel upright and the actions, each at nanoseconds from the video's start. Only the fields the
//! export needs are decoded; a line a crash cut short is skipped.

use std::path::Path;

use objc2_core_foundation::CGPoint;
use serde::Deserialize;
use trail_logging::LogValue;

use crate::LOG;
use crate::media_vocabulary::{FoldPanel, ScreenContentRotation};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct VideoTimelineHold {
    pub t: u64,
    /// Clockwise quarter turns of the device on screen (the mirror's held quarter turns).
    pub turns: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct VideoTimelineUpright {
    pub t: u64,
    pub quarter_turns: i64,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct VideoTimelinePoint {
    pub x: f64,
    pub y: f64,
    pub ms: u64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct VideoTimelineAction {
    pub t: u64,
    pub name: String,
    pub driver: String,
    pub points: Vec<VideoTimelinePoint>,
    pub duration_milliseconds: u64,
}

/// A foldable's lit panel from `t`: which one, its reported content rotation and how the device
/// was held.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VideoTimelineLit {
    pub t: u64,
    pub panel: FoldPanel,
    pub content_rotation: i64,
    pub holding: Option<String>,
}

/// A foldable's hinge reading (180 flat open, 0 closed).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct VideoTimelineHinge {
    pub t: u64,
    pub degrees: f64,
}

/// A foldable as the 3D mirror drew it while recording, exactly as drawn.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct VideoTimelineView {
    pub t: u64,
    pub hinge_angle: f64,
    /// A quaternion, x, y, z, w.
    pub rotation: [f32; 4],
    pub fold_turn_share: f64,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct VideoTimeline {
    pub holds: Vec<VideoTimelineHold>,
    pub uprights: Vec<VideoTimelineUpright>,
    pub actions: Vec<VideoTimelineAction>,
    pub foldable: bool,
    pub lits: Vec<VideoTimelineLit>,
    pub hinges: Vec<VideoTimelineHinge>,
    pub views: Vec<VideoTimelineView>,
    /// Each recorded panel (`panel-N`) and the fold panel it is, told by its buffer's shape.
    pub panels: std::collections::HashMap<String, FoldPanel>,
}

#[derive(Deserialize, Clone, Copy)]
struct Size {
    width: i64,
    height: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Display {
    panel_count: Option<i64>,
    posture: Option<String>,
    content_rotation: Option<i64>,
    native_pixel_size: Option<Size>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Geometry {
    device_physical_orientation: Option<String>,
    display: Option<Display>,
}

#[derive(Deserialize)]
struct Point {
    x: f64,
    y: f64,
    ms: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ActionEvent {
    name: String,
    driver: String,
    points: Vec<Point>,
    duration_milliseconds: Option<u64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Event {
    t: u64,
    kind: String,
    geometry: Option<Geometry>,
    upright_quarter_turns: Option<i64>,
    action: Option<ActionEvent>,
    hinge_angle_degrees: Option<f64>,
    rotation: Option<Vec<f64>>,
    fold_turn_share: Option<f64>,
    panel: Option<String>,
    pixel_size: Option<Size>,
}

impl VideoTimeline {
    /// The timeline at `path`; empty when it cannot be read.
    pub fn read(path: &Path) -> Self {
        match std::fs::read_to_string(path) {
            Ok(text) => Self::parse(&text),
            Err(error) => {
                LOG.debug("Video timeline unreadable", &[("error", LogValue::error(&error))]);
                Self::default()
            }
        }
    }

    pub fn parse(text: &str) -> Self {
        let mut timeline = Self::default();
        let mut segments: Vec<(String, Size)> = Vec::new();
        let mut native_sizes: Vec<(FoldPanel, Size)> = Vec::new();
        for line in text.split('\n').filter(|line| !line.is_empty()) {
            let Ok(event) = serde_json::from_str::<Event>(line) else { continue };
            let t = event.t;
            match event.kind.as_str() {
                "geometry" => {
                    let geometry = event.geometry.as_ref();
                    let display = geometry.and_then(|geometry| geometry.display.as_ref());
                    let holding = geometry.and_then(|geometry| geometry.device_physical_orientation.clone());
                    if display.and_then(|display| display.panel_count).unwrap_or(1) > 1 {
                        timeline.foldable = true;
                    }
                    if let Some(turns) = holding.as_deref().and_then(Self::turns)
                        && timeline.holds.last().map(|hold| hold.turns) != Some(turns)
                    {
                        timeline.holds.push(VideoTimelineHold { t, turns });
                    }
                    if let Some(quarter_turns) = event.upright_quarter_turns {
                        timeline.uprights.push(VideoTimelineUpright { t, quarter_turns: quarter_turns.rem_euclid(4) });
                    }
                    if let Some(display) = display
                        && display.panel_count.unwrap_or(1) > 1
                        && let Some(posture) = display.posture.as_deref()
                    {
                        let panel = if posture == "unfolded" { FoldPanel::Inner } else { FoldPanel::Cover };
                        if let Some(size) = display.native_pixel_size {
                            native_sizes.retain(|(known, _)| *known != panel);
                            native_sizes.push((panel, size));
                        }
                        timeline.lits.push(VideoTimelineLit {
                            t,
                            panel,
                            content_rotation: display.content_rotation.unwrap_or(0).rem_euclid(4),
                            holding,
                        });
                    }
                }
                "view" => {
                    if let (Some(hinge_angle), Some(r), Some(fold_turn_share)) =
                        (event.hinge_angle_degrees, event.rotation.as_deref(), event.fold_turn_share)
                        && let &[x, y, z, w] = r
                    {
                        timeline.views.push(VideoTimelineView {
                            t,
                            hinge_angle,
                            rotation: [x as f32, y as f32, z as f32, w as f32],
                            fold_turn_share,
                        });
                    }
                }
                "fold" => {
                    if let Some(degrees) = event.hinge_angle_degrees {
                        timeline.hinges.push(VideoTimelineHinge { t, degrees });
                    }
                }
                "segment" => {
                    if let (Some(panel), Some(size)) = (event.panel, event.pixel_size) {
                        segments.push((panel, size));
                    }
                }
                "action" => {
                    let Some(action) = event.action else { continue };
                    timeline.actions.push(VideoTimelineAction {
                        t,
                        name: action.name,
                        driver: action.driver,
                        points: action
                            .points
                            .iter()
                            .map(|point| VideoTimelinePoint { x: point.x, y: point.y, ms: point.ms })
                            .collect(),
                        duration_milliseconds: action.duration_milliseconds.unwrap_or(0),
                    });
                }
                _ => {}
            }
        }
        for (name, segment) in segments {
            let panel = native_sizes.iter().find(|(_, size)| {
                (size.width == segment.width && size.height == segment.height)
                    || (size.width == segment.height && size.height == segment.width)
            });
            match panel {
                Some((panel, _)) => timeline.panels.insert(name, *panel),
                None => timeline.panels.remove(&name),
            };
        }
        timeline.views.sort_by_key(|view| view.t);
        timeline
    }

    /// A single instant (an image Capture): held `held_quarter_turns` clockwise, its buffer turned
    /// `upright_quarter_turns` to stand upright.
    pub fn still(held_quarter_turns: i64, upright_quarter_turns: i64) -> Self {
        Self {
            holds: vec![VideoTimelineHold { t: 0, turns: held_quarter_turns }],
            uprights: vec![VideoTimelineUpright { t: 0, quarter_turns: upright_quarter_turns }],
            ..Self::default()
        }
    }

    /// A foldable at a single instant: its lit panel, hold and hinge reading.
    pub fn still_fold(
        panel: FoldPanel,
        content_rotation: i64,
        holding: Option<String>,
        hinge_angle: Option<f64>,
    ) -> Self {
        Self {
            foldable: true,
            lits: vec![VideoTimelineLit { t: 0, panel, content_rotation: content_rotation.rem_euclid(4), holding }],
            hinges: hinge_angle.map(|degrees| VideoTimelineHinge { t: 0, degrees }).into_iter().collect(),
            ..Self::default()
        }
    }

    pub fn lit(&self, t: u64) -> Option<&VideoTimelineLit> {
        self.lits.iter().rev().find(|lit| lit.t <= t).or_else(|| self.lits.first())
    }

    /// The content rotation `panel` last reported by `t` (its first report before then); `None`
    /// when it was never lit.
    pub fn content_rotation(&self, panel: FoldPanel, t: u64) -> Option<ScreenContentRotation> {
        let reports = || self.lits.iter().filter(move |lit| lit.panel == panel);
        reports()
            .rfind(|lit| lit.t <= t)
            .or_else(|| reports().next())
            .and_then(|lit| ScreenContentRotation::from_raw(lit.content_rotation))
    }

    /// The hinge at `t`, between readings; without readings the lit panel's rest: flat open for
    /// the inner panel, closed for the cover.
    pub fn hinge_angle(&self, t: u64) -> Option<f64> {
        let Some(next) = self.hinges.iter().position(|hinge| hinge.t > t) else {
            return self
                .hinges
                .last()
                .map(|hinge| hinge.degrees)
                .or_else(|| self.lit(t).map(|lit| if lit.panel == FoldPanel::Inner { 180.0 } else { 0.0 }));
        };
        if next == 0 {
            return Some(self.hinges[next].degrees);
        }
        let (a, b) = (self.hinges[next - 1], self.hinges[next]);
        // Readings come only on change: a long gap is the hinge at rest, not a slow sweep.
        if b.t.saturating_sub(a.t) >= 250_000_000 {
            return Some(a.degrees);
        }
        Some(a.degrees + (b.degrees - a.degrees) * t.saturating_sub(a.t) as f64 / b.t.saturating_sub(a.t) as f64)
    }

    /// The device held portrait, landscapeRight, upside down or landscapeLeft, as the mirror turns
    /// it; flat or unknown keeps the last hold.
    pub fn turns(orientation: &str) -> Option<i64> {
        match orientation {
            "portrait" => Some(0),
            "landscapeRight" => Some(1),
            "portraitUpsideDown" => Some(2),
            "landscapeLeft" => Some(3),
            _ => None,
        }
    }

    /// A geometry recorded without the turn falls back to the foldable's reported content
    /// rotation, which the hub turns its buffer by.
    pub fn upright_quarter_turns(&self, t: u64) -> i64 {
        self.uprights
            .iter()
            .rev()
            .find(|upright| upright.t <= t)
            .map(|upright| upright.quarter_turns)
            .or_else(|| self.lit(t).map(|lit| lit.content_rotation))
            .unwrap_or(0)
    }

    /// The device's angle on screen at `t`, in degrees: a change of hold turns the short way over
    /// 0.45 s with the mirror's easing.
    pub fn held_angle(&self, t: u64) -> f64 {
        const TURN_SECONDS: f64 = 0.45;
        let Some(first) = self.holds.first() else { return 0.0 };
        let mut angle = first.turns as f64 * 90.0;
        let mut previous = first.turns;
        for hold in &self.holds[1..] {
            if hold.t > t {
                break;
            }
            let delta = match (hold.turns - previous + 4) % 4 {
                3 => -1,
                delta => delta,
            };
            let start = angle;
            let end = angle + delta as f64 * 90.0;
            let progress = ((t - hold.t) as f64 / 1_000_000_000.0 / TURN_SECONDS).min(1.0);
            angle = start + (end - start) * smooth(progress);
            if progress < 1.0 {
                return angle;
            }
            angle = end;
            previous = hold.turns;
        }
        angle
    }
}

/// Ease in and out.
fn smooth(x: f64) -> f64 {
    if x < 0.5 { 4.0 * x * x * x } else { 1.0 - (-2.0 * x + 2.0).powi(3) / 2.0 }
}

/// A point as the interface draws it (upright, 0...1) in the panel's native buffer: the hub turned
/// the buffer `turns` clockwise to stand it up, so this turns back.
pub fn native_point(x: f64, y: f64, turns: i64) -> CGPoint {
    let mut point = CGPoint { x, y };
    for _ in 0..turns.rem_euclid(4) {
        // Counterclockwise quarter turn of the unit square.
        point = CGPoint { x: point.y, y: 1.0 - point.x };
    }
    point
}
