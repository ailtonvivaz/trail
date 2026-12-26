//! One complete request/response exchange under the gate, in a task the connection owns.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use tokio::sync::{Notify, oneshot};
use trail_base::{TrailError, TrailErrorCode, TrailResult, monotonic_deadline};
use trail_logging::LogValue;
use trail_runtime::SessionComponentFailure;

use super::{AndroidRunnerConnection, Inner, LOG, request_id};
use crate::error::{RunnerResult, cancelled_error};
use crate::protocol::AndroidRunnerPrivateProtocol as Protocol;
use crate::request_gate::AndroidRunnerRequestGateError;
use crate::timeout::{android_runner_deadline, deadline_error, with_android_runner_timeout};

#[derive(Default)]
struct Dispatch {
    /// The monotonic time the exchange reached the Runner, once it has.
    started_at: Option<u64>,
    abandoned_before_dispatch: bool,
    /// Allocated only when an in-flight input outlasts the usual queue window.
    waiting_for_dispatch: Option<Arc<Notify>>,
}

/// Whether an exchange reached the Runner, decided atomically against its caller giving up.
#[derive(Clone, Default)]
pub(crate) struct DispatchState(Arc<Mutex<Dispatch>>);

impl DispatchState {
    fn lock(&self) -> MutexGuard<'_, Dispatch> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn started_at(&self) -> Option<u64> {
        self.lock().started_at
    }

    /// Marks the exchange dispatched at `now`. False, and nothing is dispatched, when the caller
    /// already gave up on it while it was still queued.
    pub(crate) fn mark_started(&self, now: u64) -> bool {
        let mut dispatch = self.lock();
        if dispatch.abandoned_before_dispatch {
            return false;
        }
        dispatch.started_at = Some(now);
        let started = dispatch.waiting_for_dispatch.take();
        drop(dispatch);
        if let Some(started) = started {
            started.notify_one();
        }
        true
    }

    fn notify_on_dispatch(&self) -> Option<Arc<Notify>> {
        let mut dispatch = self.lock();
        if dispatch.started_at.is_some() || dispatch.abandoned_before_dispatch {
            return None;
        }
        let started = Arc::new(Notify::new());
        dispatch.waiting_for_dispatch = Some(started.clone());
        Some(started)
    }

    /// Gives up on a queued exchange: true when no byte was sent and none ever will be; false when
    /// the exchange already reached the Runner.
    pub(crate) fn abandon_if_not_started(&self) -> bool {
        let mut dispatch = self.lock();
        if dispatch.started_at.is_some() {
            return false;
        }
        dispatch.abandoned_before_dispatch = true;
        true
    }
}

/// Tells the exchange's task to stop. Dropping it without telling leaves the task running.
pub(crate) type Cancel = oneshot::Sender<()>;

/// Resolves when the caller asked the task to stop.
pub(crate) async fn cancelled(receiver: oneshot::Receiver<()>) {
    if receiver.await.is_err() {
        std::future::pending::<()>().await;
    }
}

/// The caller's side of a running exchange: dropped mid-wait, it gives the exchange up.
struct Waiting {
    cancel: Option<Cancel>,
    dispatch: DispatchState,
    drains_late_response: bool,
}

impl Waiting {
    fn cancel(&mut self) {
        if let Some(cancel) = self.cancel.take() {
            // A task that already ended has nobody to tell.
            let _ = cancel.send(());
        }
    }
}

impl Drop for Waiting {
    fn drop(&mut self) {
        // A dispatched request whose answer nobody reads misaligns the channel, unless the task
        // drains it.
        if self.dispatch.abandon_if_not_started() || !self.drains_late_response {
            self.cancel();
        }
    }
}

fn poisons_transport(code: TrailErrorCode) -> bool {
    matches!(
        code,
        TrailErrorCode::Cancelled
            | TrailErrorCode::Timeout
            | TrailErrorCode::ProtocolMismatch
            | TrailErrorCode::RunnerIncompatible
            | TrailErrorCode::RunnerUnavailable
            | TrailErrorCode::Unauthenticated
    )
}

fn task_lost(operation: &str) -> TrailError {
    TrailError::new(TrailErrorCode::RunnerUnavailable, "The Android Runner operation failed.")
        .retryable(true)
        .detail("operation", operation)
        .cause(TrailErrorCode::Internal)
}

/// The value of an exchange's task. A panic in it continues in the caller.
pub(crate) fn joined<T>(result: Result<TrailResult<T>, tokio::task::JoinError>, operation: &str) -> TrailResult<T> {
    match result {
        Ok(result) => result,
        Err(error) if error.is_panic() => std::panic::resume_unwind(error.into_panic()),
        Err(_) => Err(task_lost(operation)),
    }
}

impl Inner {
    pub(crate) async fn round_trip(&self, body: &[u8], maximum_response: usize) -> RunnerResult<Vec<u8>> {
        self.transport.send_body(body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).await?;
        self.transport.receive_body(maximum_response).await
    }
}

impl AndroidRunnerConnection {
    /// Runs one exchange under the gate.
    ///
    /// A queued exchange waits one response window. If an input still holds the gate at that
    /// point, it can wait up to that input's deadline. The Runner always gets a full response
    /// window from dispatch. What happens when the caller stops waiting depends on how far it got:
    /// - still queued behind another exchange: it is withdrawn before any byte is sent, and the
    ///   caller gets a timeout marked as an abandoned Runner read (nothing was torn down);
    /// - dispatched and `drains_late_response` (reads): the Runner is answering, just slowly (an app
    ///   in a screen transition answers every accessibility call slowly). The exchange keeps the
    ///   gate, reads the late answer, discards it, and only then admits the next request, so the
    ///   channel stays aligned and the Runner stays up. The caller gets the same marked timeout. Only
    ///   an answer that never comes within the drain bound poisons the channel;
    /// - dispatched otherwise: the channel is closed, as a request whose answer is lost leaves it
    ///   misaligned.
    pub(crate) async fn perform_exchange<T, B, F>(
        &self,
        operation: &str,
        drains_late_response: bool,
        body: B,
    ) -> TrailResult<T>
    where
        T: Send + 'static,
        B: FnOnce(Arc<Inner>, String) -> F + Send + 'static,
        F: Future<Output = RunnerResult<T>> + Send + 'static,
    {
        let inner = self.inner.clone();
        let dispatch = DispatchState::default();
        let response_timeout = inner.response_timeout;
        let bound =
            if drains_late_response { inner.late_response_drain.max(response_timeout) } else { response_timeout };
        let (cancel, cancel_requested) = oneshot::channel();
        let timer_deadline = android_runner_deadline(response_timeout, inner.clock.as_ref());
        let mut exchange = tokio::spawn({
            let inner = inner.clone();
            let dispatch = dispatch.clone();
            let operation = operation.to_owned();
            async move {
                let exchange = async {
                    let _permit = inner.gate.acquire().await?;
                    if !dispatch.mark_started(inner.clock.now()) {
                        return Err(AndroidRunnerRequestGateError::CancelledBeforeAdmission.into());
                    }
                    with_android_runner_timeout(
                        bound,
                        &operation,
                        inner.clock.as_ref(),
                        body(inner.clone(), request_id()),
                    )
                    .await
                };
                let result = tokio::select! {
                    biased;
                    result = exchange => result.map_err(|error| error.trail_error()),
                    () = cancelled(cancel_requested) => Err(cancelled_error(&operation)),
                };
                if let Err(error) = &result
                    && dispatch.started_at().is_some()
                    && poisons_transport(error.code)
                {
                    inner.transport.close().await;
                }
                result
            }
        });
        let mut waiting = Waiting { cancel: Some(cancel), dispatch: dispatch.clone(), drains_late_response };

        tokio::select! {
            biased;
            result = &mut exchange => {
                waiting.cancel = None;
                return joined(result, operation);
            }
            () = response_deadline(&inner, &dispatch, timer_deadline, response_timeout) => {}
        }

        let abandoned = || deadline_error(operation).abandoned_runner_read();
        if dispatch.abandon_if_not_started() {
            // Nothing reached the Runner; let the queued exchange go.
            waiting.cancel();
            LOG.debug(
                "android_runner_exchange_withdrawn",
                &[("operation", LogValue::private(operation)), ("reason", LogValue::private("deadline"))],
            );
            return Err(abandoned());
        }
        if drains_late_response {
            // The Runner is still answering; the exchange keeps the gate until it does.
            waiting.cancel = None;
            LOG.debug(
                "android_runner_read_abandoned",
                &[
                    ("operation", LogValue::private(operation)),
                    ("reason", LogValue::private("deadline")),
                    ("drainBoundMs", LogValue::private(bound.as_millis())),
                ],
            );
            return Err(abandoned());
        }
        // A dispatched request whose answer the caller will not read misaligns the channel.
        waiting.cancel();
        // Whatever it ends with, the caller's deadline already passed.
        let _ = joined((&mut exchange).await, operation);
        Err(deadline_error(operation))
    }
}

/// The caller's deadline: the response timeout from the call, extended to a full window from the
/// dispatch. Time spent queued is not the Runner failing to answer. A queued exchange is withdrawn.
async fn response_deadline(inner: &Inner, dispatch: &DispatchState, deadline: u64, timeout: Duration) {
    inner.clock.sleep_until(deadline).await;
    // An input can legitimately hold the channel longer than a read or a ping. Wait for
    // admission behind that input only, without lending its remaining time to the response.
    let input_deadline = inner.state().input_deadline;
    if let Some(until) = input_deadline
        && until > deadline
        && let Some(started) = dispatch.notify_on_dispatch()
    {
        tokio::select! {
            () = started.notified() => {}
            () = inner.clock.sleep_until(until) => {}
        }
    }
    if dispatch.abandon_if_not_started() {
        return;
    }
    if let Some(started_at) = dispatch.started_at() {
        let response_deadline = monotonic_deadline(timeout, started_at);
        if response_deadline > deadline {
            inner.clock.sleep_until(response_deadline).await;
        }
    }
}
