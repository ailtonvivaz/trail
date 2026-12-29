//! The order of a slot's changes: one mutation at a time, each run to its end in a task the slot
//! owns, whoever started it and whether or not that caller still waits.
//!
//! A running mutation is cancelled only by the retirement or shutdown of its generation, which asks
//! its operation to stop (`MutationContext::cancelled`); the operation stops where it can, and its
//! outcome is still reported: a mutation that reached the device and committed is reported as
//! committed. A caller that goes away only stops waiting.

use std::future::Future;
use std::pin::Pin;

use tokio::sync::oneshot;
use tokio_util::sync::CancellationToken;
use trail_base::{OnDrop, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceDisconnection, DeviceFoldState};
use trail_logging::LogValue;
use trail_runtime::{
    ApplicationSelectionKey, PlatformActionResult, SessionCallConfirmation, SessionClaimKind, SessionMutationReceipt,
    SynchronizationResult, TypedFieldReading,
};

use super::lifecycle::Retire;
use super::video_trace::PerformedDispatch;
use super::{
    DeferredClose, LOG, LeaseIdentity, Phase, SessionSlot, SlotState, cancellation_error, is_contained, terminal_reason,
};
use trail_stream::RuntimeLifecycleTerminalReason;

tokio::task_local! {
    static ASKER: ApplicationSelectionKey;
}

/// Whose selected application the running mutation works with: that of the client that asked for
/// it. Outside a mutation, the one the device's view shows.
pub(super) fn asker_selection() -> ApplicationSelectionKey {
    ASKER.try_with(Clone::clone).unwrap_or(ApplicationSelectionKey::Shared)
}

type MutationFuture = Pin<Box<dyn Future<Output = TrailResult<SessionMutationValue>> + Send>>;
type MutationOperation = Box<dyn FnOnce(MutationContext) -> MutationFuture + Send>;

/// What a running mutation knows about its place in the order.
#[derive(Debug, Clone)]
pub(crate) struct MutationContext {
    /// This mutation's sequence on the slot.
    pub(crate) sequence: u64,
    /// The sequence of the mutation started before this one.
    pub(crate) prior_sequence: u64,
    /// Cancelled when the generation retires or the daemon shuts down under the mutation. Never
    /// cancelled because the caller went away.
    pub(crate) cancelled: CancellationToken,
}

/// What a committed mutation hands back besides its receipt.
#[derive(Debug, Clone)]
pub(crate) enum SessionMutationValue {
    None,
    Input(Box<InputExecutionResult>),
    ApplicationSelection(ApplicationSelectionUpdate),
    NotificationPermission(Option<bool>),
    InstalledApplication(Option<String>),
    FoldChange { before: DeviceFoldState, after: DeviceFoldState },
}

impl SessionMutationValue {
    /// The structural failure the action's synchronization ended with, after it committed.
    fn post_action_failure_code(&self) -> Option<TrailErrorCode> {
        match self {
            Self::Input(result) => result.post_action_failure_code,
            Self::NotificationPermission(_)
            | Self::None
            | Self::ApplicationSelection(_)
            | Self::InstalledApplication(_)
            | Self::FoldChange { .. } => None,
        }
    }
}

#[derive(Debug, Clone)]
pub(crate) struct InputExecutionResult {
    pub(crate) platform: PlatformActionResult,
    /// Each platform dispatch with the fingers it put on the screen, for the video.
    pub(crate) dispatches: Vec<PerformedDispatch>,
    pub(crate) synchronization: Option<SynchronizationResult>,
    pub(crate) runtime_grounding_nanoseconds: u64,
    pub(crate) post_action_failure_code: Option<TrailErrorCode>,
    pub(crate) typed_field: Option<TypedFieldReading>,
}

#[derive(Debug, Clone)]
pub(crate) enum ApplicationSelectionUpdate {
    Select(String),
    /// A launch Trail performed: the caller's selection, and the people's too when an agent
    /// launched.
    SelectAfterLaunch(String),
    ClearIfMatching(String),
}

/// A mutation's result as its caller receives it.
#[derive(Debug, Clone)]
pub(crate) struct SessionMutationCompletion {
    pub(crate) receipt: SessionMutationReceipt,
    pub(crate) value: SessionMutationValue,
    pub(crate) selected_application_id: Option<String>,
    pub(crate) enqueued_at: u64,
    pub(crate) started_at: u64,
    pub(crate) finished_at: u64,
}

/// A mutation's place in the queue, kept until its caller is answered.
pub(super) struct MutationItem {
    sequence: u64,
    lease: LeaseIdentity,
    label: String,
    enqueued_at: u64,
    retire_on_structural_failure: bool,
    /// `SessionCallConfirmation::is_confirmed` of the call that enqueued this mutation. The task
    /// that runs it is started by whoever unblocks the queue, so it must not inherit that call's
    /// value.
    confirmed: bool,
    sender: oneshot::Sender<TrailResult<SessionMutationCompletion>>,
}

/// A mutation in the queue whose answer nobody awaits yet (`SessionSlot::mutation_answer`).
pub(super) struct QueuedMutation {
    sequence: u64,
    receiver: oneshot::Receiver<TrailResult<SessionMutationCompletion>>,
}

pub(super) struct PendingMutation {
    item: MutationItem,
    operation: MutationOperation,
}

pub(super) struct RunningMutation {
    pub(super) item: MutationItem,
    cancel: CancellationToken,
    started_at: u64,
    caller_cancelled: bool,
    /// The close of the lease's handle, dropped while this mutation ran: it runs once the mutation
    /// ended, as the caller would have closed it after hearing the outcome.
    deferred_close: Option<DeferredClose>,
}

pub(super) struct OrphanedMutation {
    running: RunningMutation,
    /// What the caller gets when the mutation fails short of committing.
    error: TrailError,
}

impl RunningMutation {
    pub(super) fn lease(&self) -> &LeaseIdentity {
        &self.item.lease
    }
}

impl SessionSlot {
    /// Runs `operation` as the next change of `lease`'s generation, after every change queued
    /// before it, and returns its receipt.
    pub(crate) async fn perform_ordered_mutation<F, Fut>(
        &self,
        lease: &LeaseIdentity,
        label: &str,
        changes_device: bool,
        operation: F,
    ) -> TrailResult<SessionMutationReceipt>
    where
        F: FnOnce() -> Fut + Send + 'static,
        Fut: Future<Output = TrailResult<()>> + Send + 'static,
    {
        let completion = self
            .enqueue_mutation(lease, label, false, !changes_device, move |_| async move {
                operation().await?;
                Ok(SessionMutationValue::None)
            })
            .await?;
        Ok(completion.receipt)
    }

    pub(crate) async fn enqueue_mutation<F, Fut>(
        &self,
        lease: &LeaseIdentity,
        label: &str,
        retire_on_structural_failure: bool,
        allowed_during_scenario_run: bool,
        operation: F,
    ) -> TrailResult<SessionMutationCompletion>
    where
        F: FnOnce(MutationContext) -> Fut + Send + 'static,
        Fut: Future<Output = TrailResult<SessionMutationValue>> + Send + 'static,
    {
        let queued =
            self.queue_mutation(lease, label, retire_on_structural_failure, allowed_during_scenario_run, operation)?;
        self.mutation_answer(queued).await
    }

    /// Puts `operation` in the queue after every change queued before it and returns at once:
    /// changes queued one after another, with no `await` between them, reach the device in that
    /// order.
    pub(super) fn queue_mutation<F, Fut>(
        &self,
        lease: &LeaseIdentity,
        label: &str,
        retire_on_structural_failure: bool,
        allowed_during_scenario_run: bool,
        operation: F,
    ) -> TrailResult<QueuedMutation>
    where
        F: FnOnce(MutationContext) -> Fut + Send + 'static,
        Fut: Future<Output = TrailResult<SessionMutationValue>> + Send + 'static,
    {
        if label.is_empty() {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Mutation label must not be empty."));
        }
        let mut state = self.lock();
        self.validate(&state, lease)?;
        if !allowed_during_scenario_run {
            self.require_no_scenario_run(&state, lease)?;
        }
        state.next_mutation_sequence = state.next_mutation_sequence.wrapping_add(1);
        let sequence = state.next_mutation_sequence;
        let (sender, receiver) = oneshot::channel();
        state.mutation_queue.push_back(PendingMutation {
            item: MutationItem {
                sequence,
                lease: lease.clone(),
                label: label.to_owned(),
                enqueued_at: self.clock.now(),
                retire_on_structural_failure,
                confirmed: SessionCallConfirmation::is_confirmed(),
                sender,
            },
            operation: Box::new(move |context| Box::pin(operation(context))),
        });
        self.start_next_mutation_if_needed(&mut state);
        Ok(QueuedMutation { sequence, receiver })
    }

    /// The answer of a queued mutation. A caller that goes away only stops waiting; a mutation
    /// that has not started by then leaves the queue.
    pub(super) async fn mutation_answer(&self, queued: QueuedMutation) -> TrailResult<SessionMutationCompletion> {
        let QueuedMutation { sequence, receiver } = queued;
        let slot = self.me.clone();
        let cancelled = OnDrop::new(move || {
            if let Some(slot) = slot.upgrade() {
                slot.cancel_mutation(sequence);
            }
        });
        let answer = receiver.await;
        cancelled.disarm();
        match answer {
            Ok(answer) => answer,
            // The slot went away with the mutation unanswered.
            Err(_) => Err(self.stale_session_error()),
        }
    }

    /// While a Scenario runs, it alone changes the device: another client's action would make its
    /// result mean nothing, whoever started it.
    fn require_no_scenario_run(&self, state: &SlotState, lease: &LeaseIdentity) -> TrailResult<()> {
        let Some(context) = state.ready.as_ref() else { return Ok(()) };
        let Some(claim) = context.claims.values().find(|claim| claim.kind == SessionClaimKind::ScenarioRun) else {
            return Ok(());
        };
        if claim.lease_id == lease.lease_id {
            return Ok(());
        }
        Err(TrailError::new(
            TrailErrorCode::ClaimConflict,
            "A Scenario is running on this device. Wait for it to finish, or cancel it.",
        )
        .retryable(true)
        .detail("deviceId", self.device_id.as_str())
        .detail("holder", SessionClaimKind::ScenarioRun.as_str())
        .detail(
            "remediation",
            format!(
                "Reading the device still works. Cancel the Run with `trail scenario cancel --device {}` (MCP: `cancel_scenario`).",
                self.device_id.as_str()
            ),
        ))
    }

    pub(super) fn start_next_mutation_if_needed(&self, state: &mut SlotState) {
        if state.running_mutation.is_some() || state.phase != Phase::Ready {
            return;
        }
        while let Some(pending) = state.mutation_queue.pop_front() {
            let PendingMutation { item, operation } = pending;
            if self.validate(state, &item.lease).is_err() {
                // Its caller may be gone; then nobody hears it.
                let _ = item.sender.send(Err(self.stale_session_error()));
                continue;
            }
            let started_at = self.clock.now();
            let prior_sequence = state.last_started_mutation_sequence;
            state.last_started_mutation_sequence = item.sequence;
            let cancel = CancellationToken::new();
            let context = MutationContext { sequence: item.sequence, prior_sequence, cancelled: cancel.clone() };
            let slot = self.me.clone();
            let sequence = item.sequence;
            let confirmed = item.confirmed;
            let asker = item.lease.selection.clone();
            tokio::spawn(async move {
                let operation = SessionCallConfirmation::scope(confirmed, operation(context));
                let work = tokio::spawn(ASKER.scope(asker, operation));
                let outcome = match work.await {
                    Ok(outcome) => outcome,
                    Err(failure) => {
                        LOG.fault(
                            "Session mutation ended without an outcome",
                            &[("panicked", LogValue::public(u64::from(failure.is_panic())))],
                        );
                        Err(TrailError::new(TrailErrorCode::Internal, "The ordered Session mutation failed.")
                            .retryable(true)
                            .cause(TrailErrorCode::Internal))
                    }
                };
                if let Some(slot) = slot.upgrade() {
                    slot.finish_mutation(sequence, outcome);
                }
            });
            state.running_mutation =
                Some(RunningMutation { item, cancel, started_at, caller_cancelled: false, deferred_close: None });
            return;
        }
    }

    fn finish_mutation(&self, sequence: u64, outcome: TrailResult<SessionMutationValue>) {
        let deferred_close = {
            let mut state = self.lock();
            if let Some(orphan) = state.orphaned_mutations.remove(&sequence) {
                self.finish_orphaned_mutation(&state, orphan, sequence, outcome)
            } else {
                match state.running_mutation.take() {
                    Some(running) if running.item.sequence == sequence => {
                        self.finish_running_mutation(&mut state, running, outcome)
                    }
                    other => {
                        state.running_mutation = other;
                        None
                    }
                }
            }
        };
        if let Some(close) = deferred_close {
            close();
        }
    }

    fn finish_running_mutation(
        &self,
        state: &mut SlotState,
        mut running: RunningMutation,
        outcome: TrailResult<SessionMutationValue>,
    ) -> Option<DeferredClose> {
        let deferred_close = running.deferred_close.take();
        let item = running.item;
        let answer = |error: TrailError| if running.caller_cancelled { cancellation_error() } else { error };

        if state.deferred_invalidation.as_ref().is_some_and(|invalidation| invalidation.lease == item.lease) {
            let Some(invalidation) = state.deferred_invalidation.take() else { return deferred_close };
            let surfaced = match &outcome {
                Err(error) => error.clone(),
                Ok(_) => invalidation.reason.clone(),
            };
            let live = state.phase == Phase::Ready
                && state.ready.as_ref().is_some_and(|context| context.token == item.lease.token);
            if live {
                let owner = state.ready.as_ref().and_then(|context| context.leases.get(&item.lease.lease_id)).cloned();
                let correlation_id = owner
                    .as_ref()
                    .map(|owner| owner.owner.correlation_id.clone())
                    .unwrap_or_else(|| self.make_id("correlation"));
                let terminal_reason = terminal_reason(&invalidation.reason);
                let mut retire = Retire::new(invalidation.reason, correlation_id, terminal_reason);
                retire.triggering_lease = owner;
                self.begin_retirement(state, retire);
            }
            let _ = item.sender.send(Err(surfaced));
            return deferred_close;
        }

        let owner = match (state.phase, state.ready.as_ref()) {
            (Phase::Ready, Some(context)) if context.token == item.lease.token => {
                context.leases.get(&item.lease.lease_id).cloned()
            }
            _ => None,
        };
        let Some(owner) = owner else {
            let _ = item.sender.send(Err(self.stale_session_error()));
            self.start_next_mutation_if_needed(state);
            self.apply_deferred_route_retirement_if_idle(state);
            return deferred_close;
        };
        let Some(context) = state.ready.as_ref() else { return deferred_close };
        let (session_id, generation) = (context.token.session_id.clone(), context.token.ordinal);

        let finished_at = self.clock.now();
        match outcome {
            Ok(value) => {
                Self::apply_application_selection_update(state, &value, &item.lease.selection);
                self.selection_changes_after(&value);
                let post_action_failure_code = value.post_action_failure_code();
                let completion = SessionMutationCompletion {
                    receipt: SessionMutationReceipt {
                        session_id,
                        generation,
                        sequence: item.sequence,
                        label: item.label.clone(),
                        committed: true,
                    },
                    value,
                    selected_application_id: state.selections.get(&item.lease.selection).cloned(),
                    enqueued_at: item.enqueued_at,
                    started_at: running.started_at,
                    finished_at,
                };
                let _ =
                    item.sender.send(if running.caller_cancelled { Err(cancellation_error()) } else { Ok(completion) });
                if let Some(code) = post_action_failure_code
                    && item.retire_on_structural_failure
                    && Self::input_failure_requires_retirement(code)
                {
                    self.begin_retirement(
                        state,
                        Retire::new(
                            TrailError::new(code, "Post-action synchronization invalidated the Session generation.")
                                .retryable(true),
                            owner.owner.correlation_id.clone(),
                            RuntimeLifecycleTerminalReason::RunnerUnavailable,
                        )
                        .triggered_by(&owner),
                    );
                    return deferred_close;
                }
            }
            Err(error) => {
                if item.retire_on_structural_failure
                    && !is_contained(&error)
                    && (Self::input_failure_requires_retirement(error.code) || error.is_device_disconnection())
                {
                    self.begin_retirement(
                        state,
                        Retire::new(
                            error.clone(),
                            owner.owner.correlation_id.clone(),
                            RuntimeLifecycleTerminalReason::RunnerUnavailable,
                        )
                        .triggered_by(&owner),
                    );
                    let _ = item.sender.send(Err(answer(error)));
                    return deferred_close;
                }
                let _ = item.sender.send(Err(answer(error)));
            }
        }
        self.start_next_mutation_if_needed(state);
        self.apply_deferred_route_retirement_if_idle(state);
        deferred_close
    }

    fn apply_application_selection_update(
        state: &mut SlotState,
        value: &SessionMutationValue,
        key: &ApplicationSelectionKey,
    ) {
        let SessionMutationValue::ApplicationSelection(update) = value else { return };
        match update {
            ApplicationSelectionUpdate::Select(application_id) => {
                state.selections.insert(key.clone(), application_id.clone());
            }
            ApplicationSelectionUpdate::SelectAfterLaunch(application_id) => {
                state.selections.insert(key.clone(), application_id.clone());
                state.selections.insert(ApplicationSelectionKey::Shared, application_id.clone());
            }
            ApplicationSelectionUpdate::ClearIfMatching(application_id) => {
                if state.selections.get(key) == Some(application_id) {
                    state.selections.remove(key);
                }
            }
        }
    }

    /// Tells the connections the selected application changed, after a selection update.
    fn selection_changes_after(&self, value: &SessionMutationValue) {
        if matches!(value, SessionMutationValue::ApplicationSelection(_)) {
            self.selection_changes.notify();
        }
    }

    fn input_failure_requires_retirement(code: TrailErrorCode) -> bool {
        matches!(
            code,
            TrailErrorCode::ActionOutcomeUnknown
                | TrailErrorCode::RunnerUnavailable
                | TrailErrorCode::RunnerIncompatible
                | TrailErrorCode::ProtocolMismatch
                | TrailErrorCode::Timeout
                | TrailErrorCode::Unauthenticated
        )
    }

    /// The caller of mutation `sequence` went away: a queued mutation leaves the queue, a running
    /// one runs to its end and nobody hears its outcome.
    fn cancel_mutation(&self, sequence: u64) {
        let mut state = self.lock();
        if let Some(index) = state.mutation_queue.iter().position(|pending| pending.item.sequence == sequence) {
            if let Some(pending) = state.mutation_queue.remove(index) {
                let _ = pending.item.sender.send(Err(cancellation_error()));
            }
            return;
        }
        if let Some(running) = state.running_mutation.as_mut().filter(|running| running.item.sequence == sequence) {
            running.caller_cancelled = true;
        }
        if let Some(orphan) = state.orphaned_mutations.get_mut(&sequence) {
            orphan.running.caller_cancelled = true;
        }
    }

    pub(super) fn cancel_pending_mutations(&self, state: &mut SlotState, lease: &LeaseIdentity) {
        let queue = std::mem::take(&mut state.mutation_queue);
        for pending in queue {
            if pending.item.lease == *lease {
                let _ = pending.item.sender.send(Err(self.stale_session_error()));
            } else {
                state.mutation_queue.push_back(pending);
            }
        }
        if let Some(running) = state.running_mutation.as_mut().filter(|running| running.item.lease == *lease) {
            running.caller_cancelled = true;
        }
        for orphan in state.orphaned_mutations.values_mut() {
            if orphan.running.item.lease == *lease {
                orphan.running.caller_cancelled = true;
            }
        }
    }

    pub(super) fn cancel_all_mutations(&self, state: &mut SlotState, error: TrailError) {
        while let Some(pending) = state.mutation_queue.pop_front() {
            let _ = pending.item.sender.send(Err(error.clone()));
        }
        if let Some(running) = state.running_mutation.take() {
            running.cancel.cancel();
            // The running mutation may already have reached the device (an action dispatched and
            // acknowledged, now settling). Its caller waits for the task to observe the
            // cancellation: a committed outcome is still reported as committed, and only a
            // mutation that failed short of committing reports `error`.
            state.orphaned_mutations.insert(running.item.sequence, OrphanedMutation { running, error });
        }
    }

    /// Resolves a mutation whose generation retired while it ran (see `cancel_all_mutations`).
    fn finish_orphaned_mutation(
        &self,
        state: &SlotState,
        orphan: OrphanedMutation,
        sequence: u64,
        outcome: TrailResult<SessionMutationValue>,
    ) -> Option<DeferredClose> {
        let OrphanedMutation { mut running, error } = orphan;
        let deferred_close = running.deferred_close.take();
        let item = running.item;
        if running.caller_cancelled {
            let _ = item.sender.send(Err(cancellation_error()));
            return deferred_close;
        }
        match outcome {
            Ok(value) => {
                LOG.notice(
                    "Session mutation committed after retirement",
                    &[
                        ("device", LogValue::id(&self.device_id)),
                        ("label", LogValue::private(&item.label)),
                        ("generation", LogValue::public(item.lease.token.ordinal)),
                    ],
                );
                let token = &item.lease.token;
                let completion = SessionMutationCompletion {
                    receipt: SessionMutationReceipt {
                        session_id: token.session_id.clone(),
                        generation: token.ordinal,
                        sequence,
                        label: item.label.clone(),
                        committed: true,
                    },
                    value,
                    selected_application_id: state.selections.get(&item.lease.selection).cloned(),
                    enqueued_at: item.enqueued_at,
                    started_at: running.started_at,
                    finished_at: self.clock.now(),
                };
                let _ = item.sender.send(Ok(completion));
            }
            Err(failure) => {
                // Cancelled by the retirement before it committed: the lease's generation is gone.
                // Any other failure (an action whose outcome is unknown) says more than stale.
                let answer = if failure.code == TrailErrorCode::Cancelled { error } else { failure };
                let _ = item.sender.send(Err(answer));
            }
        }
        deferred_close
    }

    /// Defers the close of `lease`'s handle until the mutation it runs ended, when it runs one
    /// (running or orphaned by a retirement). Returns the close back when nothing of the lease
    /// runs, for the caller to run now.
    pub(crate) fn defer_close_until_mutation_ends(
        &self,
        lease: &LeaseIdentity,
        close: DeferredClose,
    ) -> Option<DeferredClose> {
        let mut state = self.lock();
        if let Some(running) = state.running_mutation.as_mut().filter(|running| running.item.lease == *lease) {
            running.deferred_close = Some(close);
            return None;
        }
        if let Some(orphan) = state.orphaned_mutations.values_mut().find(|orphan| orphan.running.item.lease == *lease) {
            orphan.running.deferred_close = Some(close);
            return None;
        }
        Some(close)
    }
}
