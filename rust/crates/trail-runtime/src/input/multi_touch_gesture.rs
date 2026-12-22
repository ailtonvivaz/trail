//! Several fingers on the screen at once: what a map's pinch, a photo's rotation or a three-finger
//! swipe needs.

use std::future::Future;

use trail_base::{TrailError, TrailErrorCode};

use super::fingertip_layout::{fingertip_hand, fingertip_points};
use super::{InputDuration, NormalizedPoint, PerformedTouch, PerformedTouchPoint};
use crate::stream::ScreenTouchKind;

fn invalid(message: impl Into<String>) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message)
}

/// Several fingers at once. A single finger stays the plain `PhysicalInputAction` cases (`Tap`,
/// `Swipe`, …).
///
/// This is the intent an agent, the CLI or the Desktop asks for. Every platform plays the same
/// resolved [`MultiTouchPlan`], so the geometry (where each finger lands, how far apart they are,
/// the arc of a rotation) is decided once, here, and is identical on the iOS Simulator, the Android
/// Emulator and the physical devices.
///
/// Measured: the iOS Simulator and the iPhone take up to five contacts per digitizer report, the
/// Android emulator up to ten. Five is a hand.
#[derive(Debug, Clone, PartialEq)]
pub enum MultiTouchGesture {
    /// `fingers` fingers side by side, down and up together at `point` (their middle).
    Tap {
        point: NormalizedPoint,
        fingers: usize,
    },
    /// `fingers` fingers side by side moving together from `from` to `to` (their middle).
    Swipe {
        from: NormalizedPoint,
        to: NormalizedPoint,
        fingers: usize,
        duration: InputDuration,
    },
    /// `fingers` fingers evenly on a circle around `center`, its radius multiplied by `scale`
    /// (above 1 spreads, zoom in; below 1 pinches, zoom out) while the circle turns by `degrees`
    /// (positive is clockwise on screen, as y grows downward). Both can combine; a rotation is a
    /// pinch with scale 1.
    Pinch {
        center: NormalizedPoint,
        scale: f64,
        degrees: f64,
        fingers: usize,
        duration: InputDuration,
    },
    /// Each finger from `from[i]` to `to[i]`, together, in a straight line. The general form the
    /// others are shorthand for; `from == to` keeps the fingers still (a hold or a tap).
    Paths {
        from: Vec<NormalizedPoint>,
        to: Vec<NormalizedPoint>,
        duration: InputDuration,
    },
}

impl MultiTouchGesture {
    pub const MAXIMUM_FINGERS: usize = 5;
    /// The fewest fingers each shape takes: one is the single-finger action's job, except for the
    /// general `Paths`, which accepts it so a caller can compose freely.
    const MINIMUM_SHARED_FINGERS: usize = 2;

    /// Milliseconds between two reported positions while the fingers move: one display frame.
    pub const FRAME_INTERVAL_MILLISECONDS: u64 = 16;
    /// How long a multi-finger tap holds the fingers down.
    pub const TAP_HOLD_MILLISECONDS: u64 = 60;

    /// Radius of the circle a pinch starts on, in screen widths: small when spreading, wide when
    /// pinching in, so either has room to travel.
    const PINCH_SPREAD_START_RADIUS: f64 = 0.1;
    const PINCH_IN_START_RADIUS: f64 = 0.3;
    /// Radius of the circle a rotation turns on, in screen widths.
    const ROTATION_RADIUS: f64 = 0.15;
    /// Below this the fingers would land on one another.
    const MINIMUM_RADIUS: f64 = 0.02;

    pub fn finger_count(&self) -> usize {
        match self {
            Self::Tap { fingers, .. }
            | Self::Swipe { fingers, .. }
            | Self::Pinch { fingers, .. } => *fingers,
            Self::Paths { from, .. } => from.len(),
        }
    }

    pub fn duration(&self) -> Option<InputDuration> {
        match self {
            Self::Tap { .. } => None,
            Self::Swipe { duration, .. }
            | Self::Pinch { duration, .. }
            | Self::Paths { duration, .. } => Some(*duration),
        }
    }

    /// Checks what can be checked without the screen: finger counts, scale, angle and timing. Where
    /// the fingers land depends on the screen's shape and is checked by [`Self::plan`].
    pub fn validate(&self) -> Result<(), TrailError> {
        match self {
            Self::Tap { fingers, .. } => require_shared(*fingers),
            Self::Swipe {
                from,
                to,
                fingers,
                duration,
            } => {
                require_shared(*fingers)?;
                if from == to {
                    return Err(invalid(
                        "A multi-finger swipe needs distinct start and end points.",
                    ));
                }
                require_moving(*duration)
            }
            Self::Pinch {
                scale,
                degrees,
                fingers,
                duration,
                ..
            } => {
                require_shared(*fingers)?;
                if !(scale.is_finite() && (0.1..=10.0).contains(scale)) {
                    return Err(invalid("A pinch scale must be in 0.1...10."));
                }
                if !(degrees.is_finite() && (-720.0..=720.0).contains(degrees)) {
                    return Err(invalid("A pinch rotation must be in -720...720 degrees."));
                }
                if *scale == 1.0 && *degrees == 0.0 {
                    return Err(invalid(
                        "A pinch must change the scale (not 1) or turn by a non-zero angle.",
                    ));
                }
                require_moving(*duration)
            }
            Self::Paths { from, to, duration } => {
                if !(1..=Self::MAXIMUM_FINGERS).contains(&from.len()) {
                    return Err(invalid(format!(
                        "A multi-finger gesture takes 1...{} fingers.",
                        Self::MAXIMUM_FINGERS
                    )));
                }
                if to.len() != from.len() {
                    return Err(invalid("Every finger needs both a start and an end point."));
                }
                if repeats(from) || repeats(to) {
                    return Err(invalid(
                        "Two fingers cannot start or end on the same point.",
                    ));
                }
                if from != to {
                    require_moving(*duration)?;
                }
                Ok(())
            }
        }
    }

    /// The gesture as frames of finger positions, ready to play.
    ///
    /// `screen_aspect_ratio` is the screen's width over its height in points, upright, so circles
    /// stay round and spacing stays even on a normalized (`0...1` both ways) screen. Fails with
    /// `invalid_argument` when a finger would leave the screen: the caller moves the center or
    /// lowers the scale, Trail never clips a gesture into a different one.
    pub fn plan(&self, screen_aspect_ratio: f64) -> Result<MultiTouchPlan, TrailError> {
        self.validate()?;
        let aspect = screen_aspect_ratio;
        if !(aspect.is_finite() && aspect > 0.0) {
            return Err(invalid("The screen's aspect ratio must be a positive number."));
        }
        match self {
            Self::Tap { point, fingers } => {
                let points = side_by_side(*fingers, *point, aspect)?;
                Ok(MultiTouchPlan::new(
                    vec![points.clone(), points],
                    Self::TAP_HOLD_MILLISECONDS,
                ))
            }
            Self::Swipe {
                from,
                to,
                fingers,
                duration,
            } => {
                let start = side_by_side(*fingers, *from, aspect)?;
                let end = side_by_side(*fingers, *to, aspect)?;
                straight(&start, &end, *duration)
            }
            Self::Pinch {
                center,
                scale,
                degrees,
                fingers,
                duration,
            } => {
                let start_radius = if *scale == 1.0 {
                    Self::ROTATION_RADIUS
                } else if *scale > 1.0 {
                    Self::PINCH_SPREAD_START_RADIUS
                } else {
                    Self::PINCH_IN_START_RADIUS
                };
                let end_radius = start_radius * scale;
                if end_radius < Self::MINIMUM_RADIUS {
                    return Err(invalid(
                        "The pinch closes the fingers onto one another; use a scale nearer 1.",
                    ));
                }
                // Small steps along the arc: a rotation drawn as one chord would read as a pinch.
                let steps = steps(*duration).max((degrees.abs() / 5.0).ceil() as usize);
                let turn = degrees * std::f64::consts::PI / 180.0;
                let frames = (0..=steps)
                    .map(|step| {
                        let t = step as f64 / steps as f64;
                        let radius = start_radius + (end_radius - start_radius) * t;
                        circle(*fingers, *center, radius, turn * t, aspect)
                    })
                    .collect::<Result<_, _>>()?;
                Ok(MultiTouchPlan::new(frames, interval(*duration, steps)))
            }
            Self::Paths { from, to, duration } => {
                if from == to {
                    let hold = duration
                        .milliseconds
                        .max(Self::FRAME_INTERVAL_MILLISECONDS);
                    Ok(MultiTouchPlan::new(vec![from.clone(), to.clone()], hold))
                } else {
                    straight(from, to, *duration)
                }
            }
        }
    }

    /// The touches this gesture made when played as `plan`, one per finger, all going down
    /// together: the mirrors draw every finger and the video keeps them.
    pub fn performed_touches(
        &self,
        plan: &MultiTouchPlan,
        start_milliseconds: u64,
    ) -> Vec<PerformedTouch> {
        let kind = if matches!(self, Self::Tap { .. }) {
            ScreenTouchKind::Tap
        } else {
            ScreenTouchKind::Swipe
        };
        plan.paths()
            .into_iter()
            .map(|path| PerformedTouch {
                kind,
                points: path
                    .into_iter()
                    .map(|(point, ms)| PerformedTouchPoint::at(point, ms))
                    .collect(),
                duration_milliseconds: plan.duration_milliseconds(),
                start_milliseconds,
            })
            .collect()
    }
}

fn repeats(points: &[NormalizedPoint]) -> bool {
    points
        .iter()
        .enumerate()
        .any(|(i, p)| points[i + 1..].contains(p))
}

fn require_shared(fingers: usize) -> Result<(), TrailError> {
    let (low, high) = (
        MultiTouchGesture::MINIMUM_SHARED_FINGERS,
        MultiTouchGesture::MAXIMUM_FINGERS,
    );
    if !(low..=high).contains(&fingers) {
        return Err(invalid(format!(
            "A multi-finger gesture takes {low}...{high} fingers; one finger is the plain action."
        )));
    }
    Ok(())
}

fn require_moving(duration: InputDuration) -> Result<(), TrailError> {
    if duration.milliseconds < 50 {
        return Err(
            invalid("Input duration is below the supported minimum.").detail("field", "duration")
        );
    }
    Ok(())
}

fn on_screen(x: f64, y: f64) -> Result<NormalizedPoint, TrailError> {
    if !((0.0..=1.0).contains(&x) && (0.0..=1.0).contains(&y)) {
        return Err(invalid(
            "A finger of this gesture would leave the screen; move it inward or make it smaller.",
        ));
    }
    NormalizedPoint::new(x, y)
}

fn straight(
    start: &[NormalizedPoint],
    end: &[NormalizedPoint],
    duration: InputDuration,
) -> Result<MultiTouchPlan, TrailError> {
    let steps = steps(duration);
    let frames = (0..=steps)
        .map(|step| {
            let t = step as f64 / steps as f64;
            start
                .iter()
                .zip(end)
                .map(|(a, b)| NormalizedPoint::new(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t))
                .collect::<Result<Vec<_>, _>>()
        })
        .collect::<Result<_, _>>()?;
    Ok(MultiTouchPlan::new(frames, interval(duration, steps)))
}

/// Fingers as a hand puts them down, centered on `point`.
fn side_by_side(
    fingers: usize,
    point: NormalizedPoint,
    aspect: f64,
) -> Result<Vec<NormalizedPoint>, TrailError> {
    fingertip_points(fingers, point.x, point.y, aspect)
        .into_iter()
        .map(|(x, y)| on_screen(x, y))
        .collect()
}

/// The hand's fingertips at a mean `radius` screen widths from `center`, turned `turn` radians
/// clockwise: a pinch spreads and closes the hand, a rotation turns it.
fn circle(
    fingers: usize,
    center: NormalizedPoint,
    radius: f64,
    turn: f64,
    aspect: f64,
) -> Result<Vec<NormalizedPoint>, TrailError> {
    // A screen width is `aspect` screen heights: scale y so the hand keeps its shape in points.
    fingertip_hand(fingers, radius, turn)
        .into_iter()
        .map(|(dx, dy)| on_screen(center.x + dx, center.y + dy * aspect))
        .collect()
}

fn steps(duration: InputDuration) -> usize {
    ((duration.milliseconds / MultiTouchGesture::FRAME_INTERVAL_MILLISECONDS) as usize).max(1)
}

fn interval(duration: InputDuration, steps: usize) -> u64 {
    (duration.milliseconds / steps as u64).max(1)
}

/// The multi-finger gestures that can aim at an element instead of a point
/// (`ElementInputAction::MultiTouch`): the fingers go around the element's center. A swipe has no
/// element target, with one finger or many.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum ElementMultiTouch {
    /// `fingers` fingers side by side tapping the element's center.
    Tap { fingers: usize },
    /// A pinch around the element's center (see `MultiTouchGesture::Pinch`).
    Pinch {
        scale: f64,
        degrees: f64,
        fingers: usize,
        duration: InputDuration,
    },
}

impl ElementMultiTouch {
    /// The point gesture this one becomes once the element's center is known.
    pub fn gesture(self, center: NormalizedPoint) -> MultiTouchGesture {
        match self {
            Self::Tap { fingers } => MultiTouchGesture::Tap {
                point: center,
                fingers,
            },
            Self::Pinch {
                scale,
                degrees,
                fingers,
                duration,
            } => MultiTouchGesture::Pinch {
                center,
                scale,
                degrees,
                fingers,
                duration,
            },
        }
    }

    /// The same checks as the point gesture, which do not depend on where the element is.
    pub fn validate(self) -> Result<(), TrailError> {
        self.gesture(NormalizedPoint::new(0.5, 0.5)?).validate()
    }
}

/// One report of a multi-finger touch: every finger down, moved, or lifted together.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum MultiTouchPhase {
    Down,
    Move,
    Up,
}

/// A multi-finger gesture resolved to positions: `frames[0]` is where the fingers go down, every
/// later frame `frame_interval_milliseconds` after the one before, and the fingers lift at the last
/// frame. Every frame holds the same fingers, in the same order (finger `i` is the same contact
/// from down to up, which each platform turns into its own contact identity).
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct MultiTouchPlan {
    pub frames: Vec<Vec<NormalizedPoint>>,
    pub frame_interval_milliseconds: u64,
}

/// Where the multi-finger plan's reports go: a platform's touch transport.
#[async_trait::async_trait]
pub trait MultiTouchSink: Send + Sync {
    async fn send(
        &self,
        points: &[NormalizedPoint],
        phase: MultiTouchPhase,
    ) -> Result<(), TrailError>;
}

impl MultiTouchPlan {
    /// The pause between the last position and the lift, so the lift is not read as a fling.
    const LIFT_DELAY_MILLISECONDS: u64 = 16;

    /// # Panics
    /// When there is no down and up frame, or the frames do not hold the same fingers.
    pub fn new(frames: Vec<Vec<NormalizedPoint>>, frame_interval_milliseconds: u64) -> Self {
        assert!(frames.len() >= 2, "A plan has a down frame and an up frame.");
        assert!(
            frames
                .iter()
                .all(|f| f.len() == frames[0].len() && !f.is_empty()),
            "Every frame holds the same fingers."
        );
        Self {
            frames,
            frame_interval_milliseconds,
        }
    }

    pub fn finger_count(&self) -> usize {
        self.frames[0].len()
    }

    /// From the fingers going down to lifting.
    pub fn duration_milliseconds(&self) -> u64 {
        (self.frames.len() as u64 - 1) * self.frame_interval_milliseconds
    }

    /// Each finger's path, for the touches a platform reports it made (mirror and video).
    pub fn paths(&self) -> Vec<Vec<(NormalizedPoint, u64)>> {
        (0..self.finger_count())
            .map(|finger| {
                self.frames
                    .iter()
                    .enumerate()
                    .map(|(i, frame)| (frame[finger], i as u64 * self.frame_interval_milliseconds))
                    .collect()
            })
            .collect()
    }

    /// Plays the plan through a platform's `sink`: the first frame down, every later one a move
    /// after `frame_interval_milliseconds`, then up where the fingers reached. One loop for every
    /// transport, so a pinch has the same pace on each.
    ///
    /// The fingers are lifted when a report or a wait fails after they went down: an up at the last
    /// delivered frame is attempted before the error is returned, so no contact stays on the
    /// device's screen. Dropping the future skips that lift; a caller that cancels must finish it
    /// (`trail_base::run_to_completion`).
    pub async fn play<S, F>(
        &self,
        sleep_milliseconds: impl Fn(u64) -> S,
        sink: &dyn MultiTouchSink,
        lift_failed: F,
    ) -> Result<(), TrailError>
    where
        S: Future<Output = Result<(), TrailError>> + Send,
        F: Fn(TrailError),
    {
        // The first report is inside the guard too: a platform that fails after some contacts went
        // down (a partial delivery) still gets the lift at the first frame.
        let mut reached = &self.frames[0];
        let played = async {
            sink.send(&self.frames[0], MultiTouchPhase::Down).await?;
            for frame in &self.frames[1..] {
                sleep_milliseconds(self.frame_interval_milliseconds).await?;
                sink.send(frame, MultiTouchPhase::Move).await?;
                reached = frame;
            }
            sleep_milliseconds(Self::LIFT_DELAY_MILLISECONDS).await?;
            sink.send(reached, MultiTouchPhase::Up).await
        }
        .await;
        if played.is_err()
            && let Err(error) = sink.send(reached, MultiTouchPhase::Up).await
        {
            lift_failed(error);
        }
        played
    }
}
