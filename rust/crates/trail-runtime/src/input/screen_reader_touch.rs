//! How a touch meets a screen reader that explores by touch (VoiceOver, TalkBack), the same for
//! every client (CLI, MCP, scripts, the apps): every touch reaches the reader as a person's finger,
//! never past it, and the reader decides what it does. A tap moves the reader's focus to what is
//! under the finger and reads it; a double tap activates the focused element; a swipe moves through
//! the elements.
//!
//! An element action is what a person does to that element with the reader on: a tap touches it
//! (the reader focuses and reads it); a double tap or a long press first touches it, so the
//! reader's own gesture (double tap to activate, double tap and hold) acts on this element and not
//! on whatever had the focus before. A physical touch at a point goes as it is. With the reader
//! off, or where the host's touches pass the reader (`ScreenReaderState::touch_reaches_reader`),
//! nothing changes.

use std::collections::HashMap;

use trail_base::TrailError;

use super::*;

pub struct ScreenReaderTouch;

impl ScreenReaderTouch {
    /// Between the focusing touch and the gesture: past the reader's double-tap window (TalkBack's
    /// 300 ms, VoiceOver's alike) and the start of its focus speech, so the two never read as one
    /// gesture.
    pub const FOCUS_SETTLE_NANOSECONDS: u64 = 450_000_000;
    /// A one-finger move that lifts within this is a swipe to the reader (next, previous, a rotor
    /// step); one that stays down longer explores, the reader following the finger. A person's
    /// swipe takes about 100 ms and exploring takes seconds; a mouse drag on a mirror takes 200 to
    /// 300 ms, which the reader would read as exploring (VoiceOver reads a swipe only up to about
    /// 200 ms).
    pub const SWIPE_WINDOW_NANOSECONDS: u64 = 400_000_000;
    /// How long a swipe takes when it reaches the reader: well inside VoiceOver's and TalkBack's
    /// windows.
    pub const SWIPE_MILLISECONDS: u64 = 100;

    /// Whether a touch reaches the reader: it is on, and the host's touches go through it.
    pub fn reaches_reader(state: Option<&ScreenReaderState>) -> bool {
        state.is_some_and(|s| s.enabled && s.touch_reaches_reader != Some(false))
    }

    /// The touch a person makes on the element before `request`'s gesture so the reader's gesture
    /// acts on it: a tap on the same grounded element. `None` when there is none to make: the
    /// reader does not take the touch, the action is a tap (the focusing touch itself), or it types
    /// (the platform focuses its field).
    pub fn focus_request(
        request: &PlatformInputActionRequest,
        reader: Option<&ScreenReaderState>,
    ) -> Option<PlatformInputActionRequest> {
        if !Self::reaches_reader(reader) {
            return None;
        }
        let PlatformInputAction::Element(action) = &request.action else {
            return None;
        };
        match action {
            PlatformElementInputAction::DoubleTap {
                application_id,
                target,
            }
            | PlatformElementInputAction::LongPress {
                application_id,
                target,
                ..
            } => Some(PlatformInputActionRequest {
                action_id: request.action_id.clone(),
                action: PlatformInputAction::Element(PlatformElementInputAction::Tap {
                    application_id: application_id.clone(),
                    target: target.clone(),
                }),
                grounding: request.grounding.clone(),
                scrolls_past_screen_reader: false,
            }),
            PlatformElementInputAction::Tap { .. }
            | PlatformElementInputAction::Type { .. }
            | PlatformElementInputAction::Fill { .. } => None,
        }
    }

    /// `request` as the reader takes it: a one-finger swipe that lifts within
    /// `SWIPE_WINDOW_NANOSECONDS` reaches the reader at a person's swipe speed. Everything else,
    /// and a swipe meant to scroll past the reader, is unchanged.
    pub fn reader_request(
        request: InputActionRequest,
        reader: Option<&ScreenReaderState>,
    ) -> Result<InputActionRequest, TrailError> {
        if !Self::reaches_reader(reader) || request.scrolls_past_screen_reader {
            return Ok(request);
        }
        let InputAction::Physical(PhysicalInputAction::Swipe { from, to, duration }) =
            &request.action
        else {
            return Ok(request);
        };
        if !(duration.milliseconds > Self::SWIPE_MILLISECONDS
            && duration.milliseconds * 1_000_000 <= Self::SWIPE_WINDOW_NANOSECONDS)
        {
            return Ok(request);
        }
        let swipe = PhysicalInputAction::Swipe {
            from: *from,
            to: *to,
            duration: InputDuration::new(Self::SWIPE_MILLISECONDS)?,
        };
        InputActionRequest::new(
            request.action_id,
            InputAction::Physical(swipe),
            request.completion,
            request.scroll_into_view,
            request.expect_screen_reader,
            request.scrolls_past_screen_reader,
        )
    }
}

/// An event to send, `offset_nanoseconds` after the decision.
#[derive(Debug, Clone, PartialEq)]
pub struct TimedPointerEvent {
    pub event: InteractivePointerEvent,
    pub offset_nanoseconds: u64,
}

#[derive(Debug, Clone)]
struct Held {
    began: InteractivePointerEvent,
    began_at: u64,
    last: InteractivePointerEvent,
    farthest: f64,
}

#[derive(Debug, Clone)]
enum Gesture {
    /// The first frame came; the reader state is being read. Frames wait here in order.
    Deciding {
        began_at: u64,
        frames: Vec<(InteractivePointerEvent, u64)>,
    },
    Held(Box<Held>),
    /// Down on the device and following live; frames are renumbered from `next`.
    Live { next: u64 },
}

/// A live one-finger pointer (a mirror) with the reader on, held back until it shows what it is, so
/// the reader gets the gesture a person's finger makes:
///
/// - lifts within `ScreenReaderTouch::SWIPE_WINDOW_NANOSECONDS` after moving: a swipe, sent at a
///   person's speed;
/// - lifts within it without moving: the tap as it was, with its own length (so a double tap stays
///   one);
/// - still down at the end of the window: the finger goes down where it is now and follows live
///   (exploring, or touch and hold).
///
/// Several fingers, and every gesture with the reader off, pass as they come. A gesture's first
/// frame waits for `decide` (the reader state is read asynchronously); frames that arrive meanwhile
/// wait with it, so the device always gets them in order. What reaches the device is numbered from
/// one, as a provider requires.
#[derive(Debug, Default)]
pub struct ScreenReaderPointerShaper {
    gestures: HashMap<String, Gesture>,
}

impl ScreenReaderPointerShaper {
    /// A finger that moved less than this (normalized) is a tap.
    const TAP_DISTANCE: f64 = 0.01;
    const SWIPE_STEPS: u64 = 5;

    pub fn new() -> Self {
        Self::default()
    }

    /// Whether this frame starts a gesture that waits for `decide`.
    pub fn is_deciding(&self, gesture_id: &str) -> bool {
        matches!(self.gestures.get(gesture_id), Some(Gesture::Deciding { .. }))
    }

    /// When a held gesture decides it explores, without a new frame: `None` when nothing is held.
    pub fn deadline(&self, gesture_id: &str) -> Option<u64> {
        let window = ScreenReaderTouch::SWIPE_WINDOW_NANOSECONDS;
        match self.gestures.get(gesture_id) {
            Some(Gesture::Deciding { began_at, .. }) => Some(began_at.wrapping_add(window)),
            Some(Gesture::Held(held)) => Some(held.began_at.wrapping_add(window)),
            Some(Gesture::Live { .. }) | None => None,
        }
    }

    /// The frames to send now for `event`: none while its gesture waits.
    pub fn receive(
        &mut self,
        event: InteractivePointerEvent,
        now: u64,
    ) -> Result<Vec<TimedPointerEvent>, TrailError> {
        let gesture_id = event.gesture_id.clone();
        match self.gestures.remove(&gesture_id) {
            None => {
                if !(event.phase() == InteractivePointerPhase::Began && event.finger_count() == 1) {
                    return Ok(vec![at_once(event)]);
                }
                self.gestures.insert(
                    gesture_id,
                    Gesture::Deciding {
                        began_at: now,
                        frames: vec![(event, now)],
                    },
                );
                Ok(Vec::new())
            }
            Some(Gesture::Deciding {
                began_at,
                mut frames,
            }) => {
                frames.push((event, now));
                self.gestures
                    .insert(gesture_id, Gesture::Deciding { began_at, frames });
                Ok(Vec::new())
            }
            Some(Gesture::Live { next }) => {
                if !event.is_final() {
                    self.gestures.insert(
                        gesture_id,
                        Gesture::Live {
                            next: next.wrapping_add(1),
                        },
                    );
                }
                Ok(vec![at_once(renumbered(&event, next)?)])
            }
            Some(Gesture::Held(held)) => self.advance(*held, event, now),
        }
    }

    /// The reader state is known: the waiting frames go as they came (reader off) or are shaped.
    pub fn decide(
        &mut self,
        gesture_id: &str,
        reader_reaches: bool,
    ) -> Result<Vec<TimedPointerEvent>, TrailError> {
        if !self.is_deciding(gesture_id) {
            return Ok(Vec::new());
        }
        let Some(Gesture::Deciding { began_at, frames }) = self.gestures.remove(gesture_id) else {
            return Ok(Vec::new());
        };
        if !reader_reaches {
            return Ok(frames.into_iter().map(|(event, _)| at_once(event)).collect());
        }
        let mut frames = frames.into_iter();
        let Some((first, _)) = frames.next() else {
            return Ok(Vec::new());
        };
        self.gestures.insert(
            gesture_id.to_owned(),
            Gesture::Held(Box::new(Held {
                began: first.clone(),
                began_at,
                last: first,
                farthest: 0.0,
            })),
        );
        let mut sends = Vec::new();
        for (frame, at) in frames {
            sends.extend(self.receive(frame, at)?);
        }
        Ok(sends)
    }

    /// Drops whatever is held of a gesture that will never reach the device.
    pub fn forget(&mut self, gesture_id: &str) {
        self.gestures.remove(gesture_id);
    }

    /// The window ran out with the finger still down: it goes down where it is now.
    pub fn expire(
        &mut self,
        gesture_id: &str,
        now: u64,
    ) -> Result<Vec<TimedPointerEvent>, TrailError> {
        let Some(Gesture::Held(held)) = self.gestures.get(gesture_id) else {
            return Ok(Vec::new());
        };
        if now.wrapping_sub(held.began_at) < ScreenReaderTouch::SWIPE_WINDOW_NANOSECONDS {
            return Ok(Vec::new());
        }
        let down = began(&held.last)?;
        self.gestures
            .insert(gesture_id.to_owned(), Gesture::Live { next: 2 });
        Ok(vec![at_once(down)])
    }

    /// The gesture was taken out of the map; this puts back what it becomes.
    fn advance(
        &mut self,
        mut held: Held,
        event: InteractivePointerEvent,
        now: u64,
    ) -> Result<Vec<TimedPointerEvent>, TrailError> {
        let window = ScreenReaderTouch::SWIPE_WINDOW_NANOSECONDS;
        let gesture_id = event.gesture_id.clone();
        if event.finger_count() != 1 {
            // A second finger: no longer the reader's one-finger swipe or tap; it goes live as it
            // is.
            if !event.is_final() {
                self.gestures
                    .insert(gesture_id, Gesture::Live { next: 3 });
            }
            return Ok(vec![
                at_once(renumbered(&held.began, 1)?),
                at_once(renumbered(&event, 2)?),
            ]);
        }
        held.farthest = held
            .farthest
            .max(distance(held.began.point(), event.point()));
        held.last = event.clone();
        let elapsed = now.wrapping_sub(held.began_at);
        match event.phase() {
            InteractivePointerPhase::Began | InteractivePointerPhase::Moved => {
                if elapsed < window {
                    self.gestures
                        .insert(gesture_id, Gesture::Held(Box::new(held)));
                    return Ok(Vec::new());
                }
                self.gestures
                    .insert(gesture_id, Gesture::Live { next: 2 });
                Ok(vec![at_once(began(&event)?)])
            }
            // Nothing reached the device: nothing to lift.
            InteractivePointerPhase::Cancelled => Ok(Vec::new()),
            InteractivePointerPhase::Ended => {
                if elapsed >= window {
                    // The window ran out with no frame in between: a touch and hold where it
                    // lifted.
                    return Ok(vec![
                        at_once(began(&event)?),
                        TimedPointerEvent {
                            event: renumbered(&event, 2)?,
                            offset_nanoseconds: elapsed - window,
                        },
                    ]);
                }
                if held.farthest < Self::TAP_DISTANCE {
                    return Ok(vec![
                        at_once(renumbered(&held.began, 1)?),
                        TimedPointerEvent {
                            event: renumbered(&event, 2)?,
                            offset_nanoseconds: elapsed,
                        },
                    ]);
                }
                swipe(&held.began, &event)
            }
        }
    }
}

fn at_once(event: InteractivePointerEvent) -> TimedPointerEvent {
    TimedPointerEvent {
        event,
        offset_nanoseconds: 0,
    }
}

fn began(event: &InteractivePointerEvent) -> Result<InteractivePointerEvent, TrailError> {
    InteractivePointerEvent::together(
        event.gesture_id.clone(),
        1,
        InteractivePointerPhase::Began,
        &[event.point()],
    )
}

fn renumbered(
    event: &InteractivePointerEvent,
    sequence: u64,
) -> Result<InteractivePointerEvent, TrailError> {
    InteractivePointerEvent::new(event.gesture_id.clone(), sequence, event.contacts.clone())
}

/// From where the finger went down to where it lifted, in a straight line at a person's speed.
fn swipe(
    start: &InteractivePointerEvent,
    end: &InteractivePointerEvent,
) -> Result<Vec<TimedPointerEvent>, TrailError> {
    let steps = ScreenReaderPointerShaper::SWIPE_STEPS;
    let step = ScreenReaderTouch::SWIPE_MILLISECONDS * 1_000_000 / steps;
    let (from, to) = (start.point(), end.point());
    let mut timed = vec![at_once(renumbered(start, 1)?)];
    for index in 1..steps {
        let share = index as f64 / steps as f64;
        let point = NormalizedPoint::new(
            from.x + (to.x - from.x) * share,
            from.y + (to.y - from.y) * share,
        )?;
        timed.push(TimedPointerEvent {
            event: InteractivePointerEvent::together(
                start.gesture_id.clone(),
                1 + index,
                InteractivePointerPhase::Moved,
                &[point],
            )?,
            offset_nanoseconds: step * index,
        });
    }
    timed.push(TimedPointerEvent {
        event: renumbered(end, 1 + steps)?,
        offset_nanoseconds: step * steps,
    });
    Ok(timed)
}

fn distance(a: NormalizedPoint, b: NormalizedPoint) -> f64 {
    ((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).sqrt()
}
