//! What a screen stream carries to its consumer and takes from it.

use std::fmt;
use std::sync::Arc;

use super::screen_stream_binary_codec::{EncodedScreenChunk, ScreenStreamEpoch, ScreenStreamGeometry};
use super::screen_stream_connection_state::ScreenStreamConnectionState;
use crate::{TrailClientError, TrailClientErrorCode, TrailClientResult};

pub type ScreenStreamStatistics = trail_api::ScreenStreamStatisticsPayload;
pub type ScreenPointerPhase = trail_api::ScreenStreamPointerPhase;
pub type ScreenStreamCloseReason = trail_api::ScreenStreamClosedEventReason;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ScreenStreamOpened {
    pub stream_id: String,
    pub device_id: String,
    pub session_id: String,
    pub generation: u64,
    pub reconnected: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct ScreenStreamReady {
    pub epoch: ScreenStreamEpoch,
    pub sequence: u64,
    pub geometry: ScreenStreamGeometry,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ScreenStreamReconnect {
    pub attempt: usize,
    pub delay_milliseconds: u64,
    pub cause: TrailClientErrorCode,
}

/// One finger of a live mirror frame. `id` stays the same while the finger is down; it may be
/// reused once the finger has ended or been cancelled.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct ScreenPointerContact {
    pub id: u8,
    pub phase: ScreenPointerPhase,
    pub point: trail_api::NormalizedPoint,
}

impl ScreenPointerContact {
    /// Highest finger identifier.
    pub const MAXIMUM_IDENTIFIER: u8 = 9;

    pub fn new(id: u8, phase: ScreenPointerPhase, point: trail_api::NormalizedPoint) -> TrailClientResult<Self> {
        if id > Self::MAXIMUM_IDENTIFIER {
            return Err(invalid_argument(format!(
                "A screen pointer contact ID must be 0 through {}.",
                Self::MAXIMUM_IDENTIFIER
            )));
        }
        if !((0.0..=1.0).contains(&point.x) && (0.0..=1.0).contains(&point.y)) {
            return Err(invalid_argument("Normalized input coordinates must be finite values in 0...1."));
        }
        Ok(Self { id, phase, point })
    }
}

/// One frame of a human gesture on the live mirror: every finger down in it, each with its own
/// phase, so fingers come down and lift one by one. Sequence starts at one for the first frame
/// (every contact `began`) and advances by exactly one until a frame whose contacts all lifted
/// (`ended`/`cancelled`). A lifted contact leaves the next frame; a finger still down appears in
/// every frame.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct ScreenPointerEvent {
    pub gesture_id: String,
    pub sequence: u64,
    /// Every finger of the frame, in a stable order (by first `began`).
    pub contacts: Vec<ScreenPointerContact>,
}

impl ScreenPointerEvent {
    /// Most fingers down at once.
    pub const MAXIMUM_FINGER_COUNT: usize = 5;

    pub fn new(
        gesture_id: impl Into<String>,
        sequence: u64,
        phase: ScreenPointerPhase,
        point: trail_api::NormalizedPoint,
    ) -> TrailClientResult<Self> {
        Self::with_points(gesture_id, sequence, phase, vec![point])
    }

    /// Fingers that come down and lift together (ids 0...N-1, all in `phase`).
    pub fn with_points(
        gesture_id: impl Into<String>,
        sequence: u64,
        phase: ScreenPointerPhase,
        points: Vec<trail_api::NormalizedPoint>,
    ) -> TrailClientResult<Self> {
        if points.len() > Self::MAXIMUM_FINGER_COUNT {
            return Err(finger_count_error());
        }
        let contacts = (0_u8..)
            .zip(points)
            .map(|(id, point)| ScreenPointerContact::new(id, phase, point))
            .collect::<TrailClientResult<Vec<_>>>()?;
        Self::with_contacts(gesture_id, sequence, contacts)
    }

    pub fn with_contacts(
        gesture_id: impl Into<String>,
        sequence: u64,
        contacts: Vec<ScreenPointerContact>,
    ) -> TrailClientResult<Self> {
        let gesture_id = gesture_id.into();
        if gesture_id.is_empty() || gesture_id.len() > 256 {
            return Err(invalid_argument("The screen pointer gesture ID must contain 1 through 256 UTF-8 bytes."));
        }
        if sequence == 0 {
            return Err(invalid_argument("The screen pointer sequence must be positive."));
        }
        if !(1..=Self::MAXIMUM_FINGER_COUNT).contains(&contacts.len()) {
            return Err(finger_count_error());
        }
        let repeats = contacts.iter().enumerate().any(|(i, a)| contacts[..i].iter().any(|b| a.id == b.id));
        if repeats {
            return Err(invalid_argument("A screen pointer frame repeats a contact ID."));
        }
        Ok(Self { gesture_id, sequence, contacts })
    }

    pub fn points(&self) -> Vec<trail_api::NormalizedPoint> {
        self.contacts.iter().map(|contact| contact.point.clone()).collect()
    }

    /// The first finger: the whole gesture for a single finger.
    pub fn point(&self) -> &trail_api::NormalizedPoint {
        &self.contacts[0].point
    }

    pub fn finger_count(&self) -> usize {
        self.contacts.len()
    }

    /// The frame as a whole: `began` when every contact began, `ended`/`cancelled` when every
    /// contact lifted (cancelled when any was), else `moved`.
    pub fn phase(&self) -> ScreenPointerPhase {
        if self.contacts.iter().all(|contact| contact.phase == ScreenPointerPhase::Began) {
            return ScreenPointerPhase::Began;
        }
        if self.is_final() {
            let cancelled = self.contacts.iter().any(|contact| contact.phase == ScreenPointerPhase::Cancelled);
            return if cancelled { ScreenPointerPhase::Cancelled } else { ScreenPointerPhase::Ended };
        }
        ScreenPointerPhase::Moved
    }

    /// The frame lifts every finger: the gesture's last frame.
    pub fn is_final(&self) -> bool {
        self.contacts
            .iter()
            .all(|contact| matches!(contact.phase, ScreenPointerPhase::Ended | ScreenPointerPhase::Cancelled))
    }
}

fn finger_count_error() -> TrailClientError {
    invalid_argument(format!(
        "A screen pointer frame carries 1 through {} fingers.",
        ScreenPointerEvent::MAXIMUM_FINGER_COUNT
    ))
}

fn invalid_argument(message: impl Into<String>) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::InvalidArgument, message)
}

#[derive(Debug, Clone, PartialEq)]
pub enum ScreenStreamCommand {
    Type(String),
    Home,
    Back,
    AppSwitcher,
    Shake,
    /// A foldable's hinge angle (0 closed, 180 flat), applied at once with no sweep and no wait
    /// for a panel to light. For live controls; poses stay finite fold changes.
    Hinge {
        degrees: f64,
    },
    /// A foldable's physical orientation, applied at once.
    Orientation(trail_api::DevicePhysicalOrientation),
    /// One edge of a hardware button a person holds live. The daemon releases
    /// every button still down when the stream closes.
    Button(trail_api::HardwareButton, trail_api::HardwareButtonPhase),
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ScreenStreamClosed {
    pub stream_id: String,
    pub device_id: String,
    pub session_id: String,
    pub reason: ScreenStreamCloseReason,
}

/// A touch dispatched on the device by anyone but this stream's own lease, live
/// (`stream.touch`): an Input action with its whole path as it is dispatched (an element action
/// once its point resolved), or one frame of another mirror's pointer. A mirror draws it as it
/// draws its own touch. Best effort: a client that lags loses the oldest.
#[derive(Debug, Clone, PartialEq)]
pub struct ScreenTouch {
    /// The Input action's id, or the pointer's gesture id.
    pub touch_id: String,
    pub kind: trail_api::ScreenStreamTouchKind,
    pub driver: trail_api::ScreenStreamTouchDriver,
    /// A gesture's path, upright and normalized, at milliseconds from the finger going down;
    /// empty for a pointer.
    pub points: Vec<trail_api::ScreenStreamTouchPoint>,
    /// A gesture's length; the finger lifts at `max(duration, last point)`. `None` for a pointer.
    pub duration_milliseconds: Option<u64>,
    /// A pointer frame's fingers, each with its own phase; empty for a gesture.
    pub contacts: Vec<ScreenPointerContact>,
    /// The client that made the touch; `None` when the daemon could not name it.
    pub author: Option<trail_api::ClientAuthor>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum ScreenStreamEvent {
    Opened(ScreenStreamOpened),
    Ready(ScreenStreamReady),
    Chunk(EncodedScreenChunk),
    /// A multi-panel device's other panel while it draws during a fold. Its own
    /// H.264 sequence (configuration, keyframe, deltas), in the panel's native buffer layout;
    /// best effort, so it may resume only at its next keyframe.
    Companion(EncodedScreenChunk),
    Statistics(Box<ScreenStreamStatistics>),
    /// A touch someone else dispatched on the device ([`ScreenTouch`]).
    Touch(ScreenTouch),
    Reconnecting(ScreenStreamReconnect),
    Closed(ScreenStreamClosed),
}

/// The single consumer of a stream's events. Dropping a pending [`next`](Self::next) cancels the
/// whole stream.
pub struct ScreenStreamEvents {
    state: Arc<ScreenStreamConnectionState>,
    consumer_id: u64,
}

impl ScreenStreamEvents {
    /// `Ok(None)` once the stream ended; a failed stream keeps returning its error.
    pub async fn next(&mut self) -> TrailClientResult<Option<ScreenStreamEvent>> {
        self.state.next(self.consumer_id).await
    }
}

/// One connection-scoped screen stream. Calling [`close`](Self::close) releases its Runtime Session
/// lease; dropping it cancels the stream.
pub struct ScreenStream {
    pub opened: ScreenStreamOpened,
    state: Arc<ScreenStreamConnectionState>,
}

impl fmt::Debug for ScreenStream {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ScreenStream").field("opened", &self.opened).finish_non_exhaustive()
    }
}

impl ScreenStream {
    pub(super) fn new(opened: ScreenStreamOpened, state: Arc<ScreenStreamConnectionState>) -> Self {
        Self { opened, state }
    }

    /// An event iterator. Only the first one to call `next` may consume the stream.
    pub fn events(&self) -> ScreenStreamEvents {
        ScreenStreamEvents { state: self.state.clone(), consumer_id: self.state.new_consumer_id() }
    }

    pub async fn request_keyframe(&self) -> TrailClientResult<()> {
        self.state.request_keyframe().await
    }

    /// Verifies that the daemon still owns and serves this connection-scoped stream.
    pub async fn ping(&self) -> TrailClientResult<()> {
        self.state.ping().await
    }

    /// Sends one ordered human pointer phase over the stream's existing Session lease.
    pub async fn send_pointer(&self, event: ScreenPointerEvent) -> TrailClientResult<()> {
        self.state.send_pointer(event).await
    }

    /// Sends one confirmed atomic input through the stream's existing Session lease.
    pub async fn send_command(&self, command: ScreenStreamCommand) -> TrailClientResult<()> {
        self.state.send_command(command).await
    }

    /// Closes the WebSocket and releases the connection-scoped Session. Idempotent.
    pub async fn close(&self) -> TrailClientResult<()> {
        self.state.close().await
    }
}

impl Drop for ScreenStream {
    fn drop(&mut self) {
        self.state.cancel_from_drop();
    }
}
