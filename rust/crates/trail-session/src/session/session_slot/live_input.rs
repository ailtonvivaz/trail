//! Input a person drives live: a mirror's pointer, frame by frame, and the edges of a hardware
//! button. Each goes through the slot's queue, in the order it arrived.

use std::sync::{Arc, MutexGuard, PoisonError};

use tokio_util::sync::CancellationToken;
use trail_base::{SharedClock, TrailResult, capability_of};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    HardwareButton, HardwareButtonPhase, InputConnection, InteractivePointerEvent, InteractivePointerPhase,
    ScreenReaderPointerShaper, ScreenReaderStateConnection, ScreenReaderTouch, TimedPointerEvent,
};

use super::mutations::{QueuedMutation, SessionMutationValue};
use super::output::TouchPublisher;
use super::{LeaseIdentity, Phase, SessionSlot, cancellation_error};

static INPUT_LOG: Logger = Logger::new(Area::Runtime, "input");

/// Where a pointer frame stands once the shaper took it.
enum Shaped {
    /// Its mutation is in the queue.
    Queued(QueuedMutation),
    /// Its gesture waits for the reader state, with the frames to send once it is known.
    Deciding(Vec<TimedPointerEvent>),
}

impl SessionSlot {
    fn pointer_shaper(&self) -> MutexGuard<'_, ScreenReaderPointerShaper> {
        // The shaper is changed only by whole calls that leave it consistent.
        self.pointer_shaper.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) async fn perform_interactive_pointer(
        &self,
        event: InteractivePointerEvent,
        lease: &LeaseIdentity,
    ) -> TrailResult<()> {
        let (input, touches) = {
            let mut state = self.lock();
            let input = self.input_connection_in(&state, lease)?;
            self.record_video_pointer_in(&mut state, &event, lease);
            (input, self.touch_publisher(&state, lease))
        };
        let gesture_id = event.gesture_id.clone();
        let outcome = self.shape_and_queue_pointer(event, input, touches, lease).await;
        if outcome.is_err() {
            // The gesture never reaches the device: nothing of it stays held.
            self.pointer_shaper().forget(&gesture_id);
        }
        outcome
    }

    /// With the reader on, a one-finger gesture reaches it as the swipe, tap or exploring finger a
    /// person makes (`ScreenReaderPointerShaper`); the other mirrors still follow the pointer as
    /// sent. The shaper stays locked from a frame's arrival until its mutation is queued, so frames
    /// reach the device in the order they came.
    async fn shape_and_queue_pointer(
        &self,
        event: InteractivePointerEvent,
        input: Arc<dyn InputConnection>,
        touches: TouchPublisher,
        lease: &LeaseIdentity,
    ) -> TrailResult<()> {
        let shaped = {
            let mut shaper = self.pointer_shaper();
            let sends = shaper.receive(event.clone(), self.clock.now())?;
            if shaper.is_deciding(&event.gesture_id) && event.phase() == InteractivePointerPhase::Began {
                Shaped::Deciding(sends)
            } else {
                Shaped::Queued(self.queue_pointer(&event, sends, input.clone(), touches.clone(), lease)?)
            }
        };
        let deciding = match shaped {
            Shaped::Queued(queued) => return self.mutation_answer(queued).await.map(|_| ()),
            Shaped::Deciding(sends) => sends,
        };
        // Frames that arrive while the reader is read wait in the shaper with this gesture.
        let reaches = self.pointer_reaches_screen_reader().await;
        let queued = {
            let mut shaper = self.pointer_shaper();
            let mut sends = deciding;
            sends.extend(shaper.decide(&event.gesture_id, reaches)?);
            if let Some(deadline) = shaper.deadline(&event.gesture_id) {
                self.release_held_pointer_at(deadline, event.gesture_id.clone(), lease.clone());
            }
            self.queue_pointer(&event, sends, input, touches, lease)?
        };
        self.mutation_answer(queued).await.map(|_| ())
    }

    fn queue_pointer(
        &self,
        event: &InteractivePointerEvent,
        sends: Vec<TimedPointerEvent>,
        input: Arc<dyn InputConnection>,
        touches: TouchPublisher,
        lease: &LeaseIdentity,
    ) -> TrailResult<QueuedMutation> {
        let clock = self.clock.clone();
        let frame = event.clone();
        self.queue_mutation(
            lease,
            &format!("input.pointer.{}", event.phase().as_str()),
            true,
            // A finger already down when the Run starts still lifts.
            event.is_final(),
            move |context| async move {
                // The other mirrors follow the pointer live; the one that sent it draws its own.
                // One event per frame, with every finger and its own phase.
                touches.publish_pointer(&frame);
                dispatch_pointer(sends, input.as_ref(), &clock, &context.cancelled).await?;
                Ok(SessionMutationValue::None)
            },
        )
    }

    /// The window of a held pointer runs out at `deadline`: if the finger is still down then, it
    /// goes down where it is and follows live from there.
    fn release_held_pointer_at(&self, deadline: u64, gesture_id: String, lease: LeaseIdentity) {
        let slot = self.me.clone();
        let clock = self.clock.clone();
        tokio::spawn(async move {
            clock.sleep_until(deadline).await;
            if let Some(slot) = slot.upgrade() {
                slot.release_held_pointer(&gesture_id, &lease).await;
            }
        });
    }

    async fn release_held_pointer(&self, gesture_id: &str, lease: &LeaseIdentity) {
        let queued = {
            let mut shaper = self.pointer_shaper();
            let sends = match shaper.expire(gesture_id, self.clock.now()) {
                Ok(sends) => sends,
                Err(error) => {
                    INPUT_LOG.debug("screen_reader_pointer_release_failed", &[("error", LogValue::error(&error))]);
                    return;
                }
            };
            if sends.is_empty() {
                return;
            }
            let clock = self.clock.clone();
            let input = {
                let state = self.lock();
                self.input_connection_in(&state, lease)
            };
            input.and_then(|input| {
                self.queue_mutation(lease, "input.pointer.began", true, false, move |context| async move {
                    dispatch_pointer(sends, input.as_ref(), &clock, &context.cancelled).await?;
                    Ok(SessionMutationValue::None)
                })
            })
        };
        let answer = match queued {
            Ok(queued) => self.mutation_answer(queued).await.map(|_| ()),
            Err(error) => Err(error),
        };
        if let Err(error) = answer {
            INPUT_LOG.debug("screen_reader_pointer_release_failed", &[("error", LogValue::error(&error))]);
        }
    }

    /// Whether a touch reaches the device's screen reader now, read on the platform's cheap
    /// observation; a failed read counts as off and is logged.
    async fn pointer_reaches_screen_reader(&self) -> bool {
        let reader = {
            let state = self.lock();
            if state.phase != Phase::Ready {
                return false;
            }
            state
                .ready
                .as_ref()
                .and_then(|context| capability_of::<dyn ScreenReaderStateConnection, _>(&context.connection))
        };
        let Some(reader) = reader else { return false };
        match reader.screen_reader_state().await {
            Ok(state) => ScreenReaderTouch::reaches_reader(state.as_ref()),
            Err(error) => {
                INPUT_LOG.debug("screen_reader_pointer_state_unread", &[("error", LogValue::error(&error))]);
                false
            }
        }
    }

    /// One edge of a hardware button a person holds live, in order with every other change. While
    /// a Scenario runs, only a release passes: a button already down still comes up.
    pub(crate) async fn perform_hardware_button(
        &self,
        button: HardwareButton,
        phase: HardwareButtonPhase,
        lease: &LeaseIdentity,
    ) -> TrailResult<()> {
        let input = {
            let state = self.lock();
            self.input_connection_in(&state, lease)?
        };
        self.enqueue_mutation(
            lease,
            &format!("input.button.{}.{}", button.as_str(), phase.as_str()),
            true,
            phase == HardwareButtonPhase::Up,
            move |_| async move {
                input.perform_hardware_button(button, phase).await?;
                Ok(SessionMutationValue::None)
            },
        )
        .await?;
        Ok(())
    }
}

/// Sends shaped pointer frames, each at its offset from the first.
async fn dispatch_pointer(
    sends: Vec<TimedPointerEvent>,
    input: &dyn InputConnection,
    clock: &SharedClock,
    cancelled: &CancellationToken,
) -> TrailResult<()> {
    let start = clock.now();
    for timed in sends {
        if timed.offset_nanoseconds > 0 {
            let wake = start.wrapping_add(timed.offset_nanoseconds);
            tokio::select! {
                biased;
                () = cancelled.cancelled() => return Err(cancellation_error()),
                () = clock.sleep_until(wake) => {}
            }
        }
        input.perform_interactive_pointer(timed.event).await?;
    }
    Ok(())
}
