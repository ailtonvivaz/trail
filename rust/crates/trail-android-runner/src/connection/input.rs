//! Mutations. Once a byte may have reached the Runner, the exchange runs to its acknowledgement in a
//! task the connection owns, whoever stops waiting for it.

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::oneshot;
use trail_base::{OnDrop, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{
    InputConnection, InteractivePointerEvent, MultiTouchGesture, PhysicalInputAction, PlatformActionResult,
    PlatformElementInputAction, PlatformInputAction, PlatformInputActionRequest,
};

use super::exchange::{Cancel, DispatchState, cancelled, joined};
use super::{AndroidRunnerConnection, Inner, request_id};
use crate::error::{AndroidRunnerError, RunnerResult, cancelled_error};
use crate::protocol::AndroidRunnerPrivateProtocol as Protocol;
use crate::request_gate::AndroidRunnerRequestGateError;
use crate::timeout::{android_runner_deadline, deadline_error, with_android_runner_timeout};

/// Withdraws a mutation still queued when its caller goes away; a dispatched one keeps running.
struct Queued {
    cancel: Option<Cancel>,
    dispatch: DispatchState,
}

impl Drop for Queued {
    fn drop(&mut self) {
        if self.dispatch.abandon_if_not_started()
            && let Some(cancel) = self.cancel.take()
        {
            // A task that already ended has nobody to tell.
            let _ = cancel.send(());
        }
    }
}

/// A rejection the Runner established before it touched anything.
fn is_runner_rejection(error: &TrailError, known: &[TrailErrorCode]) -> bool {
    error.detail_value("origin") == Some("authenticated-android-runner") && known.contains(&error.code)
}

/// Every one of these is decided while resolving the element or earlier, before any dispatch.
const ACTION_REJECTIONS: &[TrailErrorCode] = &[
    TrailErrorCode::InvalidArgument,
    TrailErrorCode::ApplicationNotForeground,
    TrailErrorCode::ApplicationContextChanged,
    TrailErrorCode::CapabilityUnavailable,
    TrailErrorCode::TargetNotFound,
    TrailErrorCode::TargetAmbiguous,
    TrailErrorCode::TargetNotActionable,
    TrailErrorCode::InputUnsupported,
    TrailErrorCode::SystemOverlayPresent,
    TrailErrorCode::Timeout,
];

/// Established before the Runner can inject a pointer phase. State or sequence failures are
/// deliberately absent: they imply host and guest diverged and need the generation fenced to release
/// a possibly active touch.
const POINTER_REJECTIONS: &[TrailErrorCode] =
    &[TrailErrorCode::CapabilityUnavailable, TrailErrorCode::InputUnsupported];

struct Mutation {
    operation: &'static str,
    /// The queue wait, and then the answer from the dispatch.
    window: Duration,
    rejections: &'static [TrailErrorCode],
    /// The error for an acknowledgement that never came, given its cause's code.
    unknown: Box<dyn FnOnce(TrailErrorCode) -> TrailError + Send>,
}

impl AndroidRunnerConnection {
    async fn perform_mutation<T, F>(
        &self,
        mutation: Mutation,
        exchange: impl FnOnce(Arc<Inner>) -> F + Send + 'static,
    ) -> TrailResult<T>
    where
        T: Send + 'static,
        F: Future<Output = RunnerResult<T>> + Send + 'static,
    {
        let inner = self.inner.clone();
        let dispatch = DispatchState::default();
        let (cancel, cancel_requested) = oneshot::channel();
        let operation = mutation.operation;
        // Time spent behind another request never cuts an answer that is still on time: the answer
        // gets the whole window from the dispatch.
        let queue_deadline = android_runner_deadline(mutation.window, inner.clock.as_ref());
        let task = tokio::spawn({
            let dispatch = dispatch.clone();
            async move {
                let permit = tokio::select! {
                    biased;
                    permit = inner.gate.acquire() => permit.map_err(|error| error.trail_error())?,
                    () = inner.clock.sleep_until(queue_deadline) => return Err(deadline_error(operation)),
                    () = cancelled(cancel_requested) => return Err(cancelled_error(operation)),
                };
                if !dispatch.mark_started(inner.clock.now()) {
                    return Err(AndroidRunnerRequestGateError::CancelledBeforeAdmission.trail_error());
                }
                // From here on the transport may have accepted mutation bytes. No failure beyond
                // this fence is retryable by this generation.
                let result = {
                    // A long hold or a large text must not block other requests for its entire
                    // deadline. Allow at most the window waits of a double tap.
                    let limit =
                        inner.response_timeout.saturating_add(Duration::from_millis(2 * WINDOW_SYNC_MILLISECONDS));
                    let window = mutation.window.min(limit);
                    inner.state().input_deadline = Some(android_runner_deadline(window, inner.clock.as_ref()));
                    let _clear = OnDrop::new(|| inner.state().input_deadline = None);
                    with_android_runner_timeout(
                        mutation.window,
                        operation,
                        inner.clock.as_ref(),
                        exchange(inner.clone()),
                    )
                    .await
                };
                let error = match result {
                    Ok(value) => return Ok(value),
                    Err(AndroidRunnerError::Trail(error)) if is_runner_rejection(&error, mutation.rejections) => {
                        return Err(error);
                    }
                    Err(error) => error,
                };
                // Fenced while the permit is still held: a queued mutation must not start before the
                // uncertain generation is closed.
                inner.gate.invalidate();
                inner.state().mutation_outcome_uncertain = true;
                drop(permit);
                inner.transport.close().await;
                Err((mutation.unknown)(error.trail_error().code))
            }
        });
        let _queued = Queued { cancel: Some(cancel), dispatch };
        joined(task.await, operation)
    }
}

#[async_trait]
impl InputConnection for AndroidRunnerConnection {
    async fn perform_input(&self, request: PlatformInputActionRequest) -> TrailResult<PlatformActionResult> {
        self.require_open()?;
        // Encoding is the final host-side validation boundary: an Android target holding only a
        // Runtime stable ID is rejected here, before admission and before any byte reaches the
        // Runner.
        let request_id = request_id();
        let body = Protocol::action_body(&request_id, &request).map_err(|error| error.trail_error())?;
        let action_id = request.action_id.clone();
        let mutation = Mutation {
            operation: "android-runner-action",
            window: action_deadline(&request.action, self.inner.response_timeout),
            rejections: ACTION_REJECTIONS,
            unknown: Box::new(move |cause| {
                TrailError::new(
                    TrailErrorCode::ActionOutcomeUnknown,
                    "The Android Runner action may have executed, but its authenticated acknowledgement was not received.",
                )
                .detail("actionId", action_id)
                .detail("cause", cause.as_str())
            }),
        };
        self.perform_mutation(mutation, move |inner| async move {
            let response = inner.round_trip(&body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
            Protocol::action_result(&response, &request_id, &inner.runner_instance_id, &request)
        })
        .await
    }

    async fn perform_interactive_pointer(&self, event: InteractivePointerEvent) -> TrailResult<()> {
        self.require_open()?;
        // The Runner's pointer protocol carries one finger; several go below the guest (the
        // Emulator's gRPC, scrcpy). Never drop all but finger 0 silently.
        if event.finger_count() != 1 {
            return Err(TrailError::new(
                TrailErrorCode::InputUnsupported,
                "The Android Runner takes one finger per interactive pointer gesture.",
            )
            .detail("capability", "interactivePointer.multiFinger")
            .detail("fingers", event.finger_count().to_string()));
        }
        let request_id = request_id();
        let body = Protocol::interactive_pointer_body(&request_id, &event).map_err(|error| error.trail_error())?;
        let (gesture_id, sequence, phase) = (event.gesture_id.clone(), event.sequence, event.phase());
        let mutation = Mutation {
            operation: "android-runner-pointer",
            window: self.inner.response_timeout,
            rejections: POINTER_REJECTIONS,
            unknown: Box::new(move |cause| {
                TrailError::new(
                    TrailErrorCode::ActionOutcomeUnknown,
                    "The Android Runner pointer phase may have executed, but its authenticated acknowledgement was not received.",
                )
                .detail("gestureId", gesture_id)
                .detail("sequence", sequence.to_string())
                .detail("phase", phase.as_str())
                .detail("cause", cause.as_str())
            }),
        };
        // A missing or malformed acknowledgement fences the whole generation, so a stale DOWN can
        // never overlap a later gesture on the same connection.
        self.perform_mutation(mutation, move |inner| async move {
            let response = inner.round_trip(&body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
            Protocol::validate_interactive_pointer_result(&response, &request_id, &inner.runner_instance_id, &event)
        })
        .await
    }
}

/// UiAutomation synchronizes injected key and touch events with window transitions.
/// Allow for both ends of a press, even when the device accepts the input.
const WINDOW_SYNC_MILLISECONDS: u64 = 2 * 5_000;
const PRESS_DEADLINE_MILLISECONDS: u64 = 2_000 + WINDOW_SYNC_MILLISECONDS;
const DOUBLE_TAP_DEADLINE_MILLISECONDS: u64 = 3_000 + 2 * WINDOW_SYNC_MILLISECONDS;

/// A directed edit can tap the field, then wait up to five seconds for focus.
const FOCUS_HANDOFF_DEADLINE_MILLISECONDS: u64 = 5_000 + WINDOW_SYNC_MILLISECONDS;

/// A fill's clear: select-all and one delete, or the key fallback for a long value.
const FILL_CLEAR_DEADLINE_MILLISECONDS: u64 = 10000;

fn text_deadline_milliseconds(text: &str) -> u64 {
    (text.chars().count() as u64).saturating_mul(250).saturating_add(5000)
}

/// The response timeout plus what the action itself takes on the device.
pub(super) fn action_deadline(action: &PlatformInputAction, base: Duration) -> Duration {
    use PhysicalInputAction as Physical;
    use PlatformElementInputAction as Element;
    let milliseconds = match action {
        PlatformInputAction::Physical(physical) => match physical {
            Physical::Tap { .. }
            | Physical::PressKey { .. }
            | Physical::Home
            | Physical::Back { .. }
            | Physical::AppSwitcher => PRESS_DEADLINE_MILLISECONDS,
            Physical::Shake => 2000,
            Physical::DoubleTap { .. } => DOUBLE_TAP_DEADLINE_MILLISECONDS,
            Physical::LongPress { duration, .. } | Physical::Swipe { duration, .. } => {
                duration.milliseconds + PRESS_DEADLINE_MILLISECONDS
            }
            Physical::Drag { hold_duration, move_duration, .. } => {
                hold_duration.milliseconds + move_duration.milliseconds + PRESS_DEADLINE_MILLISECONDS
            }
            Physical::PressButton { hold, .. } => hold.milliseconds + 2000,
            Physical::MultiTouch(gesture) => {
                gesture.duration().map_or(MultiTouchGesture::TAP_HOLD_MILLISECONDS, |d| d.milliseconds)
                    + PRESS_DEADLINE_MILLISECONDS
            }
            Physical::TypeFocused { text } => text_deadline_milliseconds(text),
        },
        PlatformInputAction::Element(element) => match element {
            Element::Tap { .. } => PRESS_DEADLINE_MILLISECONDS,
            Element::DoubleTap { .. } => DOUBLE_TAP_DEADLINE_MILLISECONDS,
            Element::LongPress { duration, .. } => duration.milliseconds + PRESS_DEADLINE_MILLISECONDS,
            Element::Type { text, .. } => {
                text_deadline_milliseconds(text).saturating_add(FOCUS_HANDOFF_DEADLINE_MILLISECONDS)
            }
            // The clear runs before the text; its length is only known on the device.
            Element::Fill { text, .. } => text_deadline_milliseconds(text)
                .saturating_add(FOCUS_HANDOFF_DEADLINE_MILLISECONDS + FILL_CLEAR_DEADLINE_MILLISECONDS),
        },
    };
    base.saturating_add(Duration::from_millis(milliseconds))
}
