//! The live input of one screen stream: a gesture frame by frame, commands and held buttons.

use std::collections::HashSet;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

use tokio::sync::{Mutex, MutexGuard};
use trail_base::{TrailError, TrailErrorCode, TrailResult, run_to_completion};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    HardwareButton, HardwareButtonPhase, InteractivePointerContact, InteractivePointerEvent, InteractivePointerPhase,
    NormalizedPoint, SessionClaimKind,
};
use trail_session::SessionHandle;

use crate::screen_stream_interactive_command::ScreenStreamInteractiveCommand;

static LOG: Logger = Logger::new(Area::Daemon, "screen-stream.pointer");

struct ActiveFinger {
    id: u8,
    point: NormalizedPoint,
}

struct ActiveGesture {
    gesture_id: String,
    claim_id: String,
    sequence: u64,
    /// Every finger still down as of the last accepted frame, in the order they began, with the
    /// last point of each.
    fingers: Vec<ActiveFinger>,
}

impl ActiveGesture {
    fn is_followed_by(&self, event: &InteractivePointerEvent) -> bool {
        self.gesture_id == event.gesture_id
            && self.sequence.checked_add(1) == Some(event.sequence)
            && self.is_consistent_with(event)
    }

    /// A continuing frame lists every finger still down exactly once (`Moved`, or lifting), may
    /// add fingers that begin on a free id, and never carries more than the maximum at once.
    fn is_consistent_with(&self, event: &InteractivePointerEvent) -> bool {
        let down: HashSet<u8> = self.fingers.iter().map(|finger| finger.id).collect();
        // A finger already down can no longer begin; an id that is not down can only begin.
        let phases_agree = event
            .contacts
            .iter()
            .all(|contact| down.contains(&contact.id) != (contact.phase == InteractivePointerPhase::Began));
        let listed: HashSet<u8> =
            event.contacts.iter().map(|contact| contact.id).filter(|id| down.contains(id)).collect();
        phases_agree && listed == down && event.finger_count() <= InteractivePointerEvent::MAXIMUM_FINGER_COUNT
    }
}

fn fingers_down(event: &InteractivePointerEvent) -> Vec<ActiveFinger> {
    let stays = |phase| matches!(phase, InteractivePointerPhase::Began | InteractivePointerPhase::Moved);
    let contacts = event.contacts.iter().filter(|contact| stays(contact.phase));
    contacts.map(|contact| ActiveFinger { id: contact.id, point: contact.point }).collect()
}

#[derive(Default)]
struct LiveInput {
    active: Option<ActiveGesture>,
    /// Buttons this stream holds down. Each is released when its `Up` arrives or the stream
    /// closes, so a client that disappears mid-hold never leaves the device's button pressed.
    held_buttons: HashSet<HardwareButton>,
}

/// Every operation runs to its end even when its caller goes away: the device must never be left
/// with a finger down that nobody remembers.
pub(crate) struct ScreenStreamPointerController {
    handle: Arc<SessionHandle>,
    closing: AtomicBool,
    /// Locked by the one operation in flight; another one meanwhile is refused, never queued.
    input: Mutex<LiveInput>,
}

impl ScreenStreamPointerController {
    pub(crate) fn new(handle: Arc<SessionHandle>) -> Arc<Self> {
        Arc::new(Self { handle, closing: AtomicBool::new(false), input: Mutex::default() })
    }

    fn begin(&self, busy: &str) -> TrailResult<MutexGuard<'_, LiveInput>> {
        match self.input.try_lock() {
            Ok(input) if !self.closing.load(Ordering::Acquire) => Ok(input),
            _ => Err(TrailError::new(TrailErrorCode::ClaimConflict, busy)),
        }
    }

    pub(crate) async fn perform(self: &Arc<Self>, event: InteractivePointerEvent) -> TrailResult<()> {
        let pointer = self.clone();
        run_to_completion(async move {
            let mut input = pointer.begin("Another interactive input operation is still in flight.")?;
            pointer.apply(&mut input, event).await
        })
        .await
    }

    async fn apply(&self, input: &mut LiveInput, event: InteractivePointerEvent) -> TrailResult<()> {
        let starts_gesture = event.contacts.iter().all(|contact| contact.phase == InteractivePointerPhase::Began);
        if starts_gesture && input.active.as_ref().is_none_or(|active| active.gesture_id != event.gesture_id) {
            // One client drives one stream and sends frames in order, so a new gesture means it
            // gave up on the old one (a frame it never sent); holding the old claim would refuse
            // every touch until the stream closed.
            self.cancel_active(input, "superseded by a new gesture").await;
            return self.start(input, event).await;
        }
        if !input.active.as_ref().is_some_and(|active| active.is_followed_by(&event)) {
            // The client drops its gesture on any refused frame, so the gesture held here ends
            // too; otherwise its claim would refuse every later input.
            self.cancel_active(input, "out-of-order frame").await;
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The pointer gesture frame is stale or out of order.",
            ));
        }
        if let Err(error) = self.handle.access().perform_interactive_pointer(event.clone()).await {
            self.cancel_active(input, "frame failure").await;
            return Err(error);
        }
        if event.is_final() {
            if let Some(ended) = input.active.take() {
                self.handle.release_claim(&ended.claim_id);
            }
        } else if let Some(active) = &mut input.active {
            active.sequence = event.sequence;
            active.fingers = fingers_down(&event);
        }
        Ok(())
    }

    async fn start(&self, input: &mut LiveInput, event: InteractivePointerEvent) -> TrailResult<()> {
        let claim_id = self.handle.acquire_claim(SessionClaimKind::InteractiveInput)?;
        if let Err(error) = self.handle.access().perform_interactive_pointer(event.clone()).await {
            self.handle.release_claim(&claim_id);
            return Err(error);
        }
        let fingers = fingers_down(&event);
        input.active =
            Some(ActiveGesture { gesture_id: event.gesture_id, claim_id, sequence: event.sequence, fingers });
        Ok(())
    }

    pub(crate) async fn perform_atomic(self: &Arc<Self>, command: ScreenStreamInteractiveCommand) -> TrailResult<()> {
        let pointer = self.clone();
        run_to_completion(async move {
            let mut input = pointer.begin("An interactive pointer gesture or command is already active.")?;
            if let ScreenStreamInteractiveCommand::Button(button, phase) = command {
                return pointer.perform_button(&mut input, button, phase).await;
            }
            // The client sends a command only between gestures: a gesture still held here is one
            // whose end it never sent.
            pointer.cancel_active(&mut input, "superseded by a command").await;
            let claim_id = pointer.handle.acquire_claim(SessionClaimKind::InteractiveInput)?;
            let performed = pointer.perform_command(&command).await;
            pointer.handle.release_claim(&claim_id);
            performed
        })
        .await
    }

    async fn perform_command(&self, command: &ScreenStreamInteractiveCommand) -> TrailResult<()> {
        let access = self.handle.access();
        let namespace = access.device_id().namespace();
        let started = Instant::now();
        let elapsed = || LogValue::public(started.elapsed().as_millis());
        let performed = async {
            match command {
                ScreenStreamInteractiveCommand::FoldDrive(drive) => access.drive_fold(*drive).await.map(drop),
                ScreenStreamInteractiveCommand::Orientation(orientation) => {
                    access.set_device_orientation(*orientation).await.map(drop)
                }
                _ => {
                    let request = command.input_request(namespace)?;
                    let kind = request.action.summary().kind;
                    let mode = request.completion.mode;
                    let receipt = access.perform_input(request).await?;
                    LOG.debug(
                        "Screen stream command performed",
                        &[
                            ("command", LogValue::public(kind.as_str())),
                            ("completion", LogValue::public(mode.as_str())),
                            ("action", LogValue::id(&receipt.action_id)),
                            ("elapsed.ms", elapsed()),
                        ],
                    );
                    Ok(())
                }
            }
        }
        .await;
        performed.inspect_err(|error: &TrailError| {
            LOG.debug(
                "Screen stream command failed",
                &[
                    ("command", LogValue::private(format_args!("{command:?}"))),
                    ("namespace", LogValue::public(namespace.as_str())),
                    ("elapsed.ms", elapsed()),
                    ("error.code", LogValue::public(error.code)),
                ],
            );
        })
    }

    /// A button edge never ends a touch in progress, whose claim refuses the edge meanwhile. Each
    /// edge takes the input claim only for its own dispatch, so a button stays down between them
    /// without keeping anybody from the screen.
    async fn perform_button(
        &self,
        input: &mut LiveInput,
        button: HardwareButton,
        phase: HardwareButtonPhase,
    ) -> TrailResult<()> {
        let claim_id = self.handle.acquire_claim(SessionClaimKind::InteractiveInput)?;
        let performed = self.handle.access().perform_hardware_button(button, phase).await;
        self.handle.release_claim(&claim_id);
        match phase {
            // A failed `Down` may still have pressed: it is kept to release at close.
            HardwareButtonPhase::Down => {
                input.held_buttons.insert(button);
            }
            // A failed `Up` stays held for the same reason.
            HardwareButtonPhase::Up if performed.is_ok() => {
                input.held_buttons.remove(&button);
            }
            HardwareButtonPhase::Up => {}
        }
        performed
    }

    async fn release_held_buttons(&self, input: &mut LiveInput, context: &'static str) {
        for button in input.held_buttons.drain() {
            let released = async {
                let claim_id = self.handle.acquire_claim(SessionClaimKind::InteractiveInput)?;
                let released = self.handle.access().perform_hardware_button(button, HardwareButtonPhase::Up).await;
                self.handle.release_claim(&claim_id);
                released
            };
            if let Err(error) = released.await {
                LOG.debug(
                    "Best-effort hardware button release failed",
                    &[
                        ("context", LogValue::public(context)),
                        ("button", LogValue::public(button.as_str())),
                        ("error", LogValue::error(&error)),
                    ],
                );
            }
        }
    }

    /// Lets go of everything the stream still holds, once the operation in flight has ended.
    pub(crate) async fn close(&self) {
        self.closing.store(true, Ordering::Release);
        let mut input = self.input.lock().await;
        self.release_held_buttons(&mut input, "stream close").await;
        self.cancel_active(&mut input, "stream close").await;
    }

    /// Ends the gesture held here, if any, with one frame that cancels every finger still down at
    /// its last point.
    async fn cancel_active(&self, input: &mut LiveInput, context: &'static str) {
        let Some(gesture) = input.active.take() else { return };
        if let Some(sequence) = gesture.sequence.checked_add(1) {
            let cancelled = async {
                let cancel = |finger: &ActiveFinger| {
                    InteractivePointerContact::new(finger.id, InteractivePointerPhase::Cancelled, finger.point)
                };
                let contacts = gesture.fingers.iter().map(cancel).collect::<TrailResult<Vec<_>>>()?;
                let event = InteractivePointerEvent::new(&gesture.gesture_id, sequence, contacts)?;
                self.handle.access().perform_interactive_pointer(event).await
            };
            if let Err(error) = cancelled.await {
                LOG.debug(
                    "Best-effort interactive pointer cancellation failed",
                    &[
                        ("context", LogValue::public(context)),
                        ("gesture", LogValue::id(&gesture.gesture_id)),
                        ("error", LogValue::error(&error)),
                    ],
                );
            }
        }
        self.handle.release_claim(&gesture.claim_id);
    }
}
