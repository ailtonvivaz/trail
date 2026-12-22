//! Turns the per-finger frames of a live pointer gesture into the writes the `dtuhidd` transport
//! makes, without touching a wire.
//!
//! Two wires carry a touch on Xcode 27: the single-finger digitizer event and the 0x09 contact
//! report. Only the digitizer carries the edge mark that makes the system's edge gestures (Home,
//! Notification Center, Back) fire; a 0x09 swipe from the bottom edge is an ordinary touch in the
//! app (measured on Xcode 27). So a gesture whose first finger lands away from every edge is on
//! 0x09 from its first frame (a pinch that starts with one finger never hands over), and one that
//! starts on an edge stays on the digitizer path while it is the only finger. When a second finger
//! comes down (a frame with a `Began` contact beside a finger that is already down) the first finger
//! is lifted on the digitizer path and every active finger is put down again in one 0x09 report
//! (`touching`), with the identifiers the frames carry. The hand-over is a lift plus a new touch for
//! the first finger: the digitizer path and the 0x09 path keep separate contact state in the guest,
//! so there is no way to continue one finger across them. The gesture then stays on 0x09 until it
//! ends, even when it is back to one finger, so the finger that stays down is never moved between
//! wires again. A gesture that starts with two or more fingers is on 0x09 from its first frame.
//!
//! With VoiceOver on, a first finger stays on the digitizer path wherever it lands: VoiceOver reads
//! a finger at rest (a tap, a double tap) only from the digitizer, and ignores it on 0x09 (measured
//! on Xcode 27; a moving finger reached it on both). A second finger hands over as above.
//!
//! On 0x09 a finger that lifts is reported once with `touching == false` in the frame it ends and is
//! left out of the following frames, which the stream's frames already do.

use std::sync::Arc;

use trail_runtime::{InteractivePointerEvent, InteractivePointerPhase, NormalizedPoint};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Stage {
    Down,
    Move,
    Up,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) struct Contact {
    pub id: u8,
    pub point: NormalizedPoint,
    pub touching: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Step {
    /// One finger on the digitizer path.
    Single(NormalizedPoint, Stage),
    /// Every finger of the frame on the 0x09 path; lifted fingers carry `touching == false`.
    Contacts(Vec<Contact>),
}

/// Whether a finger landing at this point starts on a screen edge (in the digitizer's space).
pub(crate) type StartsOnEdge = Arc<dyn Fn(NormalizedPoint) -> bool + Send + Sync>;

#[derive(Clone)]
pub(crate) struct IosSimulatorInteractiveTouchTracker {
    is_multi_contact: bool,
    /// A first finger stays on the digitizer path wherever it lands (VoiceOver is on).
    single_finger_on_digitizer: bool,
    starts_on_edge: StartsOnEdge,
    /// Fingers still down after the last frame, with their last point.
    active: Vec<Contact>,
}

impl IosSimulatorInteractiveTouchTracker {
    pub(crate) fn new(single_finger_on_digitizer: bool, starts_on_edge: StartsOnEdge) -> Self {
        Self { is_multi_contact: false, single_finger_on_digitizer, starts_on_edge, active: Vec::new() }
    }

    #[cfg(test)]
    pub(crate) fn is_multi_contact(&self) -> bool {
        self.is_multi_contact
    }

    #[cfg(test)]
    pub(crate) fn active(&self) -> &[Contact] {
        &self.active
    }

    /// The writes one frame needs, in order.
    pub(crate) fn advance(&mut self, event: &InteractivePointerEvent) -> Vec<Step> {
        use InteractivePointerPhase::{Began, Moved};
        let frame: Vec<Contact> = event
            .contacts
            .iter()
            .map(|c| Contact { id: c.id, point: c.point, touching: matches!(c.phase, Began | Moved) })
            .collect();
        let mut steps = Vec::new();
        let was_empty = self.active.is_empty();
        if !self.is_multi_contact
            && was_empty
            && frame.len() == 1
            && frame[0].touching
            && !self.single_finger_on_digitizer
            && !(self.starts_on_edge)(frame[0].point)
        {
            self.is_multi_contact = true;
        }
        if !self.is_multi_contact {
            if let [contact] = frame[..] {
                let stage = match (contact.touching, was_empty) {
                    (true, true) => Stage::Down,
                    (true, false) => Stage::Move,
                    (false, _) => Stage::Up,
                };
                self.active = if contact.touching { vec![contact] } else { Vec::new() };
                return vec![Step::Single(contact.point, stage)];
            }
            // A second finger: hand the first one over to 0x09.
            if let Some(first) = self.active.first() {
                let landed = frame.iter().find(|c| c.id == first.id).map_or(first.point, |c| c.point);
                steps.push(Step::Single(landed, Stage::Up));
            }
            self.is_multi_contact = true;
        }
        self.active = frame.iter().copied().filter(|c| c.touching).collect();
        steps.push(Step::Contacts(frame));
        steps
    }

    /// The writes that put every finger still down back up (a gesture cut short).
    pub(crate) fn release(&self) -> Vec<Step> {
        let Some(first) = self.active.first() else { return Vec::new() };
        if self.is_multi_contact {
            return vec![Step::Contacts(self.active.iter().map(|c| Contact { touching: false, ..*c }).collect())];
        }
        vec![Step::Single(first.point, Stage::Up)]
    }
}
