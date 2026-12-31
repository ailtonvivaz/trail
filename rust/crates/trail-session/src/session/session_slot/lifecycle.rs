//! Generations of a slot: creation, leases, claims, retirement, quarantine, recovery and shutdown.

use std::collections::HashSet;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;

use tokio::sync::oneshot;
use tokio_util::sync::CancellationToken;
use trail_application::{ApplicationContextConnection, SessionApplicationContext};
use trail_base::{
    DeviceEnvironment, OnDrop, RuntimeDeadlineOutcome, SharedClock, TrailError, TrailErrorCode, TrailResult,
    capability_of, runtime_deadline, with_runtime_deadline,
};
use trail_device::{
    DeviceDisconnection, DeviceObservedState, DeviceRestoreCoordinator, DeviceRestoreKey, DeviceRestoreLifetime,
    DeviceRestoreMoment, DeviceRestoring, SafeDiagnostic,
};
use trail_logging::LogValue;
use trail_runtime::{
    ApplicationSelectionKey, CleanupFailure, ConfirmableEffect, ConfirmationRequest, ConfirmationScope,
    DeviceSessionConnection, GenerationToken, RuntimeShutdownPreparingConnection, SessionCallConfirmation,
    SessionClaimKind, SessionClientKind, SessionClientKindExt, SessionConnectionContext,
    SessionContextBindingConnection, SessionHealth, SessionOwnerRequest, SessionOwnerSnapshot, SessionPingReceipt,
    SessionPingScope, SessionTeardownReport,
};
use trail_stream::{
    RuntimeLifecycleOwnerContext, RuntimeLifecycleTerminal, RuntimeLifecycleTerminalReason, RuntimeLifecycleTransition,
};

use super::super::session_handle::DeviceSessionAccess;
use super::super::session_lease_change::SessionLeaseChangeKind;
use super::super::slot_task::{SlotTask, deadline_unless_cancelled};
use super::super::{PassiveSessionAccess, RuntimePolicy, SessionAdapter};
use super::mutations::asker_selection;
use super::{
    ClaimRecord, CreationContext, CreationWaiter, DeferredInvalidation, GrantDelivery, LOG, LeaseGrant, LeaseIdentity,
    LeaseRecord, LifecycleRecord, PassiveCall, Phase, PlannedGeneration, QuarantineContext, ReadyContext,
    RetirementContext, SessionSlot, SlotState, TransitionRecord, cancellation_error, duration, is_contained,
    lifecycle_claim, lifecycle_owner, new_generation_may_recover, terminal, terminal_reason,
};

type BoxFuture<T> = Pin<Box<dyn Future<Output = T> + Send>>;

/// How a creation attempt ended.
enum CreationOutcome {
    Success { token: GenerationToken, connection: Arc<dyn DeviceSessionConnection> },
    Failure { error: TrailError, absence_proven: bool, cleanup_failures: Vec<CleanupFailure> },
}

/// What the build of a generation needs, taken from the slot when the attempt starts.
struct BuildContext {
    adapter: Arc<dyn SessionAdapter>,
    device_id: trail_base::DeviceId,
    daemon_boot_id: String,
    planned: PlannedGeneration,
    policy: RuntimePolicy,
    clock: SharedClock,
    restore: Arc<DeviceRestoreCoordinator>,
    binding_context: Box<dyn Fn(&GenerationToken) -> SessionConnectionContext + Send + Sync>,
}

/// Why the lease fence of a ready generation failed.
enum ReadyFenceFailure {
    /// The fence retired the generation for a cause the next generation may fix: the open creates
    /// that generation once instead of failing the caller.
    RetiredGeneration(TrailError),
    Failed(TrailError),
}

/// What an open does once the slot's state was read.
enum OpenStep {
    Creation(String, oneshot::Receiver<Result<GrantDelivery, TrailError>>),
    Transition(String, oneshot::Receiver<Result<(), TrailError>>),
    Ready,
}

/// One retirement of the ready generation.
pub(super) struct Retire {
    pub(super) reason: TrailError,
    pub(super) correlation_id: String,
    pub(super) terminal_reason: RuntimeLifecycleTerminalReason,
    pub(super) triggering_owner: Option<RuntimeLifecycleOwnerContext>,
    pub(super) triggering_lease: Option<LeaseRecord>,
    pub(super) no_later_than: Option<u64>,
    /// The retirement is expected (a USB reconfiguration): logged at debug level.
    pub(super) expected: bool,
}

impl Retire {
    pub(super) fn new(
        reason: TrailError,
        correlation_id: String,
        terminal_reason: RuntimeLifecycleTerminalReason,
    ) -> Self {
        Self {
            reason,
            correlation_id,
            terminal_reason,
            triggering_owner: None,
            triggering_lease: None,
            no_later_than: None,
            expected: false,
        }
    }

    pub(super) fn triggered_by(mut self, lease: &LeaseRecord) -> Self {
        self.triggering_lease = Some(lease.clone());
        self
    }
}

/// The teardown of one generation.
struct StartRetirement {
    token: GenerationToken,
    connection: Arc<dyn DeviceSessionConnection>,
    created_at: u64,
    reason: TrailError,
    correlation_id: String,
    terminal_reason: RuntimeLifecycleTerminalReason,
    triggering_owner: Option<RuntimeLifecycleOwnerContext>,
    triggering_lease_id: Option<String>,
    application_context: Option<SessionApplicationContext>,
    no_later_than: Option<u64>,
}

impl StartRetirement {
    fn new(
        token: GenerationToken,
        connection: Arc<dyn DeviceSessionConnection>,
        created_at: u64,
        reason: TrailError,
        correlation_id: String,
        terminal_reason: RuntimeLifecycleTerminalReason,
    ) -> Self {
        Self {
            token,
            connection,
            created_at,
            reason,
            correlation_id,
            terminal_reason,
            triggering_owner: None,
            triggering_lease_id: None,
            application_context: None,
            no_later_than: None,
        }
    }
}

fn no_longer_admitting() -> TrailError {
    TrailError::new(TrailErrorCode::DaemonUnavailable, "The Runtime is no longer admitting Sessions.")
}

fn daemon_shutting_down() -> TrailError {
    TrailError::new(TrailErrorCode::DaemonUnavailable, "The daemon is shutting down.")
}

fn daemon_shut_down() -> TrailError {
    TrailError::new(TrailErrorCode::DaemonUnavailable, "The daemon is shut down.")
}

fn platform_connection_unavailable() -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "The native Session connection does not implement the requested capability.",
    )
    .detail("capability", "platformConnection")
}

impl SessionSlot {
    // MARK: - Confirmation and restore

    /// `confirmation_required` unless confirmed now or earlier in this Session.
    pub(crate) fn require_confirmation(
        &self,
        request: &ConfirmationRequest,
        confirmed: bool,
        lease: &LeaseIdentity,
    ) -> TrailResult<()> {
        let mut state = self.lock();
        self.validate(&state, lease)?;
        Self::confirm(&mut state, request, confirmed)
    }

    fn confirm(state: &mut SlotState, request: &ConfirmationRequest, confirmed: bool) -> TrailResult<()> {
        let Some(context) = state.ready.as_mut() else { return Err(request.required_error()) };
        let confirmation = (request.effect.clone(), request.subject.clone());
        if request.scope == ConfirmationScope::Session && context.confirmed_effects.contains(&confirmation) {
            return Ok(());
        }
        if !confirmed {
            return Err(request.required_error());
        }
        if request.scope == ConfirmationScope::Session {
            context.confirmed_effects.insert(confirmation);
        }
        Ok(())
    }

    /// Confirmation for a connection (no lease): same memory as the lease variant, bound to the
    /// generation.
    fn require_confirmation_for_token(
        &self,
        request: &ConfirmationRequest,
        confirmed: bool,
        token: &GenerationToken,
    ) -> TrailResult<()> {
        let mut state = self.lock();
        if state.phase != Phase::Ready || state.ready.as_ref().map(|context| &context.token) != Some(token) {
            return Err(self.stale_session_error());
        }
        Self::confirm(&mut state, request, confirmed)
    }

    /// The view of this Session a connection of generation `token` gets
    /// (`SessionContextBindingConnection`). The closures answer for this generation only and do
    /// not keep the slot alive.
    fn session_connection_context(&self, token: &GenerationToken) -> SessionConnectionContext {
        let selected = {
            let slot = self.me.clone();
            let token = token.clone();
            Arc::new(move || -> BoxFuture<Option<String>> {
                let asker = asker_selection();
                let slot = slot.clone();
                let token = token.clone();
                Box::pin(async move { slot.upgrade()?.selected_application_id_for_token(&token, &asker) })
            })
        };
        let confirmation = {
            let slot = self.me.clone();
            let token = token.clone();
            Arc::new(move |request: ConfirmationRequest| -> BoxFuture<TrailResult<()>> {
                let confirmed = SessionCallConfirmation::is_confirmed();
                let slot = slot.clone();
                let token = token.clone();
                Box::pin(async move {
                    match slot.upgrade() {
                        Some(slot) => slot.require_confirmation_for_token(&request, confirmed, &token),
                        None => Err(request.required_error()),
                    }
                })
            })
        };
        let mut context = SessionConnectionContext::new(selected, confirmation);
        let changes = self.selection_changes.clone();
        context.selection_changes = Arc::new(move || changes.stream());
        context
    }

    pub(crate) fn confirmed_effects(&self, lease: &LeaseIdentity) -> HashSet<ConfirmableEffect> {
        let state = self.lock();
        if self.validate(&state, lease).is_err() {
            return HashSet::new();
        }
        let confirmed = state.ready.iter().flat_map(|context| &context.confirmed_effects);
        confirmed.map(|(effect, _)| effect.clone()).collect()
    }

    /// Writes the original BEFORE the change; the write error aborts the change.
    pub(crate) fn record_restore(
        &self,
        key: DeviceRestoreKey,
        original: Vec<u8>,
        lifetime: DeviceRestoreLifetime,
        lease: &LeaseIdentity,
    ) -> TrailResult<()> {
        let restoring = {
            let state = self.lock();
            let (context, _) = self.ready_lease(&state, lease)?;
            capability_of::<dyn DeviceRestoring, _>(&context.connection).is_some()
        };
        if !restoring {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This device's connection cannot undo changes; nothing was changed.",
            )
            .detail("capability", "restore"));
        }
        let key_value = key.as_str().to_owned();
        self.restore.record(key, original, lifetime, &lease.token.session_id).map_err(|error| {
            RESTORE_LOG.debug(
                "ledger_write_failed",
                &[
                    ("device", LogValue::public(self.device_id.clone())),
                    ("key", LogValue::private(&key_value)),
                    ("error", LogValue::error(&error)),
                ],
            );
            TrailError::new(
                TrailErrorCode::Internal,
                "Trail could not save what the device has now, so it changed nothing.",
            )
            .detail("restoreKey", key_value.as_str())
        })
    }

    pub(crate) fn forget_restore(&self, key: &DeviceRestoreKey, lease: &LeaseIdentity) -> TrailResult<()> {
        {
            let state = self.lock();
            self.validate(&state, lease)?;
        }
        if let Err(error) = self.restore.forget(key) {
            // The entry is undone again at the next moment, which is harmless.
            RESTORE_LOG.debug(
                "ledger_forget_failed",
                &[
                    ("device", LogValue::public(self.device_id.clone())),
                    ("key", LogValue::private(key.as_str())),
                    ("error", LogValue::error(&error)),
                ],
            );
        }
        Ok(())
    }

    /// What the last restore left in the ledger (`restore_pending`), for the device diagnostic.
    pub(crate) fn restore_pending_diagnostics(&self) -> Vec<SafeDiagnostic> {
        self.restore.pending_diagnostics()
    }

    // MARK: - Open

    /// Grants a lease on the ready generation, creating one when there is none.
    ///
    /// A ready generation whose lease fence finds its Runner gone (killed, uninstalled or replaced
    /// from outside since the last command) is retired, and the open goes on to create the next
    /// generation, which verifies and installs the Runner again. Nothing of the caller's operation
    /// ran yet, so this holds for reads and actions alike. Once per open: a fence that fails on the
    /// new generation too is the caller's error.
    ///
    /// A passive owner (`is_passive`) only joins a ready generation: it never creates one, so it
    /// never takes the device from whoever has it, never starts a Runner and never brings back a
    /// generation that lost its own.
    pub(crate) async fn open(&self, owner: &SessionOwnerRequest) -> TrailResult<LeaseGrant> {
        let mut reopened_after_runner_loss = false;
        loop {
            let step = {
                let mut state = self.lock();
                if state.shutdown_requested {
                    return Err(no_longer_admitting());
                }
                if !matches!(state.phase, Phase::Ready | Phase::Closed) && self.is_passive(&state, owner.client_kind) {
                    return Err(self.not_in_use_error(&state));
                }
                match state.phase {
                    Phase::Vacant => {
                        if state.ownership.is_none() {
                            match self.ownership_registry.acquire(&self.device_id) {
                                Ok(held) => state.ownership = Some(held),
                                Err(error) => {
                                    if error.code == TrailErrorCode::DeviceInUse {
                                        state.device_left_since_last_generation = true;
                                    }
                                    return Err(error);
                                }
                            }
                            state.ownership_earned = false;
                        }
                        let (waiter_id, receiver) = self.enqueue_creation(&mut state, owner)?;
                        OpenStep::Creation(waiter_id, receiver)
                    }
                    Phase::Creating => {
                        if state.creation.as_ref().is_some_and(|creation| creation.accepts_waiters) {
                            let (waiter_id, receiver) = self.enqueue_creation(&mut state, owner)?;
                            OpenStep::Creation(waiter_id, receiver)
                        } else {
                            let (waiter_id, receiver) =
                                self.register_transition_waiter(&mut state, &owner.correlation_id);
                            OpenStep::Transition(waiter_id, receiver)
                        }
                    }
                    Phase::Ready => OpenStep::Ready,
                    Phase::Retiring | Phase::Quarantined => {
                        let (waiter_id, receiver) = self.register_transition_waiter(&mut state, &owner.correlation_id);
                        OpenStep::Transition(waiter_id, receiver)
                    }
                    Phase::Closed => return Err(no_longer_admitting()),
                }
            };
            match step {
                OpenStep::Creation(waiter_id, receiver) => return self.await_creation(waiter_id, receiver).await,
                OpenStep::Transition(waiter_id, receiver) => self.await_transition(waiter_id, receiver).await?,
                OpenStep::Ready => match self.acquire_ready(owner).await {
                    Ok(grant) => return Ok(grant),
                    Err(ReadyFenceFailure::Failed(error)) => return Err(error),
                    Err(ReadyFenceFailure::RetiredGeneration(failure)) => {
                        {
                            let state = self.lock();
                            if self.is_passive(&state, owner.client_kind) {
                                return Err(self.not_in_use_error(&state));
                            }
                        }
                        if reopened_after_runner_loss {
                            return Err(failure);
                        }
                        reopened_after_runner_loss = true;
                        LOG.notice(
                            "Session reopens after its Runner was lost",
                            &[
                                ("device", LogValue::public(self.device_id.clone())),
                                ("error.code", LogValue::public(failure.code)),
                            ],
                        );
                    }
                },
            }
        }
    }

    /// Whether an owner of `kind` may only read this device through a generation someone else
    /// opened: a physical device nobody asked to use. A use request lifts it for everyone.
    pub(super) fn is_passive(&self, state: &SlotState, kind: SessionClientKind) -> bool {
        !state.usage_requested
            && kind.opens_only_used_devices()
            && self.device_id.namespace().environment() == DeviceEnvironment::Physical
    }

    /// Whether a lease keeps the ready generation from retiring for idleness.
    pub(super) fn has_retaining_lease(&self, state: &SlotState, context: &ReadyContext) -> bool {
        context.leases.values().any(|lease| !self.is_passive(state, lease.owner.client_kind))
    }

    /// What a passive owner hears when there is no generation to read through.
    fn not_in_use_error(&self, state: &SlotState) -> TrailError {
        if state.ownership.is_none()
            && let Some(holder) = self.ownership_registry.foreign_holder(&self.device_id)
        {
            return holder.in_use_error(&self.device_id, None);
        }
        TrailError::new(TrailErrorCode::DeviceNotReady, "Trail is not using this device.")
            .retryable(true)
            .detail("deviceId", self.device_id.as_str())
            .detail("reason", "not_in_use")
    }

    /// Only the transition that just prepared and claimed this device may start the new
    /// generation here. This does not turn a passive observer into a standing use request.
    pub(crate) async fn open_prepared(&self, owner: &SessionOwnerRequest) -> TrailResult<LeaseGrant> {
        let (waiter, receiver) = {
            let mut state = self.lock();
            if state.shutdown_requested || state.phase != Phase::Vacant || state.ownership.is_none() {
                return Err(no_longer_admitting());
            }
            self.enqueue_creation(&mut state, owner)?
        };
        self.await_creation(waiter, receiver).await
    }

    /// Joins the creation of the next generation, starting it on a vacant slot.
    fn enqueue_creation(
        &self,
        state: &mut SlotState,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<(String, oneshot::Receiver<Result<GrantDelivery, TrailError>>)> {
        let waiter_id = self.make_id("waiter");
        let owner_id = self.make_id("owner");
        let requested_at = self.clock.now();
        if state.phase == Phase::Vacant {
            self.start_creation(
                state,
                owner.correlation_id.clone(),
                RuntimeLifecycleOwnerContext { owner_id: owner_id.clone(), client_kind: owner.client_kind },
            );
        }
        if state.phase != Phase::Creating {
            return Err(self.stale_session_error());
        }
        let Some(context) = state.creation.as_mut().filter(|context| context.accepts_waiters) else {
            return Err(self.stale_session_error());
        };
        let (sender, receiver) = oneshot::channel();
        context
            .waiters
            .insert(waiter_id.clone(), CreationWaiter { owner: owner.clone(), owner_id, requested_at, sender });
        Ok((waiter_id, receiver))
    }

    async fn await_creation(
        &self,
        waiter_id: String,
        receiver: oneshot::Receiver<Result<GrantDelivery, TrailError>>,
    ) -> TrailResult<LeaseGrant> {
        let slot = self.me.clone();
        let cancelled = OnDrop::new(move || {
            if let Some(slot) = slot.upgrade() {
                slot.cancel_creation_waiter(&waiter_id);
            }
        });
        let answer = receiver.await;
        cancelled.disarm();
        match answer {
            Ok(Ok(delivery)) => Ok(delivery.take()),
            Ok(Err(error)) => Err(error),
            // Every path answers its waiters; a slot that went away answers nothing.
            Err(_) => Err(self.stale_session_error()),
        }
    }

    fn start_creation(
        &self,
        state: &mut SlotState,
        correlation_id: String,
        initiating_owner: RuntimeLifecycleOwnerContext,
    ) {
        debug_assert_eq!(state.phase, Phase::Vacant);
        state.next_generation = state.next_generation.wrapping_add(1);
        let planned = PlannedGeneration {
            attempt_id: self.make_id("attempt"),
            session_id: self.make_id("session"),
            ordinal: state.next_generation,
            created_at: self.clock.now(),
            correlation_id: correlation_id.clone(),
            initiating_owner: Some(initiating_owner.clone()),
        };
        state.creation = Some(CreationContext {
            planned: planned.clone(),
            accepts_waiters: true,
            waiters: Default::default(),
            task: None,
        });
        self.transition(
            state,
            Phase::Creating,
            TransitionRecord {
                session_id: Some(planned.session_id.clone()),
                generation: Some(planned.ordinal),
                correlation_id,
                owner: Some(initiating_owner),
                ..TransitionRecord::default()
            },
        );

        let device_returned = state.device_left_since_last_generation;
        state.device_left_since_last_generation = false;
        let slot = self.me.clone();
        let build = BuildContext {
            adapter: self.adapter.clone(),
            device_id: self.device_id.clone(),
            daemon_boot_id: self.daemon_boot_id.clone(),
            planned: planned.clone(),
            policy: self.policy,
            clock: self.clock.clone(),
            restore: self.restore.clone(),
            binding_context: Box::new(move |token| match slot.upgrade() {
                Some(slot) => slot.session_connection_context(token),
                None => SessionConnectionContext::new(
                    Arc::new(|| -> BoxFuture<Option<String>> { Box::pin(async { None }) }),
                    Arc::new(|request: ConfirmationRequest| -> BoxFuture<TrailResult<()>> {
                        Box::pin(async move { Err(request.required_error()) })
                    }),
                ),
            }),
        };
        let slot = self.me.clone();
        let attempt_id = planned.attempt_id.clone();
        let task = SlotTask::spawn(move |cancel| async move {
            if device_returned {
                build.adapter.device_returned(&build.device_id).await;
            }
            let outcome = Self::build_session(build, &cancel).await;
            if let Some(slot) = slot.upgrade() {
                slot.finish_creation(&attempt_id, outcome).await;
            }
        });
        if let Some(creation) = state.creation.as_mut() {
            creation.task = Some(task);
        }
    }

    async fn build_session(context: BuildContext, cancel: &CancellationToken) -> CreationOutcome {
        let cancelled_creation = || CreationOutcome::Failure {
            error: TrailError::new(TrailErrorCode::Cancelled, "Session creation was cancelled."),
            absence_proven: true,
            cleanup_failures: Vec::new(),
        };
        // The adapter's calls run to their end: a creation asked to stop finds out between them,
        // and a connection it made meanwhile is torn down before the creation reports.
        if cancel.is_cancelled() {
            return cancelled_creation();
        }
        let resolved = context.adapter.resolve_device(&context.device_id).await;
        let device = match resolved {
            Ok(device) => device,
            Err(error) => {
                return CreationOutcome::Failure { error, absence_proven: true, cleanup_failures: Vec::new() };
            }
        };
        if cancel.is_cancelled() {
            return cancelled_creation();
        }
        let boot_identity = match (&device.observed_state, &device.boot_identity) {
            (DeviceObservedState::Started, Some(boot_identity)) => boot_identity.clone(),
            _ => {
                return CreationOutcome::Failure {
                    error: TrailError::new(
                        TrailErrorCode::DeviceNotReady,
                        "The selected device is not already started.",
                    )
                    .retryable(true)
                    .detail("deviceId", context.device_id.as_str()),
                    absence_proven: true,
                    cleanup_failures: Vec::new(),
                };
            }
        };

        let token = GenerationToken {
            daemon_boot_id: context.daemon_boot_id.clone(),
            device_id: context.device_id.clone(),
            boot_identity,
            ordinal: context.planned.ordinal,
            session_id: context.planned.session_id.clone(),
        };

        let created = context.adapter.create_session(&device, &token, &context.policy).await;
        let connection = match created {
            Ok(connection) => connection,
            Err(failure) => {
                return CreationOutcome::Failure {
                    error: failure.error,
                    absence_proven: failure.resource_absence_proven,
                    cleanup_failures: Vec::new(),
                };
            }
        };

        let readiness: TrailResult<()> = async {
            if cancel.is_cancelled() {
                return Err(cancellation_error());
            }
            // Platform policy that needs the Session (app under test, confirmation); the closures
            // answer for this generation only and do not keep the slot alive.
            if let Some(binding) = capability_of::<dyn SessionContextBindingConnection, _>(&connection) {
                binding.bind_session((context.binding_context)(&token));
            }
            connection.confirm_lease_readiness().await?;
            if cancel.is_cancelled() {
                return Err(cancellation_error());
            }
            Ok(())
        }
        .await;
        match readiness {
            Ok(()) => {
                // Before the Session is published: what a dead daemon, an earlier Session that
                // could not undo, or a device that vanished left behind.
                if let Some(restoring) = capability_of::<dyn DeviceRestoring, _>(&connection) {
                    context
                        .restore
                        .apply(DeviceRestoreMoment::Acquisition { session_id: token.session_id.clone() }, restoring)
                        .await;
                }
                CreationOutcome::Success { token, connection }
            }
            Err(error) => {
                let deadline = runtime_deadline(context.policy.retirement_deadline_nanoseconds, context.clock.as_ref());
                let report = shutdown_connection(connection, &token, deadline, &context.clock, Some(cancel)).await;
                CreationOutcome::Failure {
                    error,
                    absence_proven: report.resource_absence_proven,
                    cleanup_failures: report.failures,
                }
            }
        }
    }

    /// The waiters of a creation attempt as they stand now, which an invalidation may have
    /// answered and removed since the attempt was read.
    fn take_current_creation_waiters(state: &mut SlotState, attempt_id: &str) -> Vec<CreationWaiter> {
        match state.creation.as_mut() {
            Some(creation) if creation.planned.attempt_id == attempt_id => {
                creation.waiters.drain().map(|(_, waiter)| waiter).collect()
            }
            _ => Vec::new(),
        }
    }

    async fn finish_creation(&self, attempt_id: &str, outcome: CreationOutcome) {
        match outcome {
            CreationOutcome::Success { token, connection } => {
                self.publish_created_generation(attempt_id, token, connection).await;
            }
            CreationOutcome::Failure { error, absence_proven, cleanup_failures } => {
                let mut state = self.lock();
                if !Self::is_current_attempt(&state, attempt_id) {
                    return;
                }
                let Some(context) = state.creation.take() else { return };
                state.last_failure = Some(error.clone());
                state.cleanup_failures.extend(cleanup_failures);
                for waiter in context.waiters.into_values() {
                    // A waiter that went away hears nothing.
                    let _ = waiter.sender.send(Err(error.clone()));
                }
                let planned = context.planned;
                if absence_proven {
                    let destination = if state.shutdown_requested { Phase::Closed } else { Phase::Vacant };
                    self.transition(
                        &mut state,
                        destination,
                        TransitionRecord {
                            session_id: Some(planned.session_id.clone()),
                            generation: Some(planned.ordinal),
                            correlation_id: planned.correlation_id.clone(),
                            owner: planned.initiating_owner.clone(),
                            terminal: Some(terminal(
                                RuntimeLifecycleTerminalReason::SetupFailed,
                                Some(error.code),
                                error.causes.clone(),
                                Some(true),
                            )),
                            ..TransitionRecord::default()
                        },
                    );
                    if destination == Phase::Vacant {
                        Self::resume_transition_waiters(&mut state);
                    } else {
                        Self::fail_transition_waiters(&mut state, &error);
                    }
                } else {
                    state.quarantine = Some(QuarantineContext {
                        planned: planned.clone(),
                        token: None,
                        failure: error.clone(),
                        correlation_id: planned.correlation_id.clone(),
                        recovery_deadline: None,
                        recovery_correlation_id: None,
                        recovery_started_at: None,
                        recovery_task: None,
                    });
                    self.transition(
                        &mut state,
                        Phase::Quarantined,
                        TransitionRecord {
                            session_id: Some(planned.session_id.clone()),
                            generation: Some(planned.ordinal),
                            correlation_id: planned.correlation_id.clone(),
                            owner: planned.initiating_owner.clone(),
                            terminal: Some(terminal(
                                RuntimeLifecycleTerminalReason::SetupFailed,
                                Some(error.code),
                                error.causes.clone(),
                                Some(false),
                            )),
                            ..TransitionRecord::default()
                        },
                    );
                    // Waiters that arrived after creation stopped accepting belong to the next
                    // admission attempt. Wake them so they can enter the explicit recovery path.
                    Self::resume_transition_waiters(&mut state);
                }
            }
        }
    }

    fn is_current_attempt(state: &SlotState, attempt_id: &str) -> bool {
        state.phase == Phase::Creating
            && state.creation.as_ref().is_some_and(|creation| creation.planned.attempt_id == attempt_id)
    }

    /// Hands a created generation to its waiters, or retires it when nobody waits any more.
    async fn publish_created_generation(
        &self,
        attempt_id: &str,
        token: GenerationToken,
        connection: Arc<dyn DeviceSessionConnection>,
    ) {
        let current = Self::is_current_attempt(&self.lock(), attempt_id);
        if !current {
            let deadline = runtime_deadline(self.policy.retirement_deadline_nanoseconds, self.clock.as_ref());
            let report = shutdown_connection(connection, &token, deadline, &self.clock, None).await;
            let mut state = self.lock();
            if state.phase != Phase::Closed {
                state.cleanup_failures.extend(report.failures);
            }
            return;
        }
        let (planned, selections) = {
            let mut state = self.lock();
            let Some(context) = state.creation.as_ref() else { return };
            let planned = context.planned.clone();
            if state.shutdown_requested || context.waiters.is_empty() || !context.accepts_waiters {
                let error = if state.shutdown_requested {
                    state.shutdown_error.clone().unwrap_or_else(daemon_shutting_down)
                } else {
                    TrailError::new(TrailErrorCode::Cancelled, "All Session waiters cancelled.")
                };
                let terminal_reason = if state.shutdown_requested {
                    state.shutdown_terminal_reason
                } else {
                    RuntimeLifecycleTerminalReason::Cancelled
                };
                if let Some(context) = state.creation.take() {
                    for waiter in context.waiters.into_values() {
                        let _ = waiter.sender.send(Err(error.clone()));
                    }
                }
                self.start_retirement(
                    &mut state,
                    StartRetirement::new(
                        token,
                        connection,
                        planned.created_at,
                        error,
                        planned.correlation_id.clone(),
                        terminal_reason,
                    ),
                );
                return;
            }
            (planned, state.selections.clone())
        };

        let application_context = match capability_of::<dyn ApplicationContextConnection, _>(&connection) {
            Some(provider) => {
                let context = SessionApplicationContext::with_intervals(
                    provider,
                    self.clock.clone(),
                    self.policy.application_context_heartbeat_nanoseconds,
                    self.policy.application_context_degraded_poll_nanoseconds,
                    self.policy.application_context_degraded_ceiling_nanoseconds,
                );
                context.restore_selections(selections);
                match context.start().await {
                    Ok(()) => Some(context),
                    Err(failure) => {
                        let mut state = self.lock();
                        // The waiters as they are now: an invalidation during the start answered
                        // and removed its own.
                        for waiter in Self::take_current_creation_waiters(&mut state, attempt_id) {
                            let _ = waiter.sender.send(Err(failure.clone()));
                        }
                        state.creation = None;
                        self.start_retirement(
                            &mut state,
                            StartRetirement::new(
                                token,
                                connection,
                                planned.created_at,
                                failure,
                                planned.correlation_id.clone(),
                                RuntimeLifecycleTerminalReason::SetupFailed,
                            ),
                        );
                        return;
                    }
                }
            }
            None => None,
        };

        let mut state = self.lock();
        // The application context start suspends; an invalidation in that window already answered
        // the waiters it held, so the Session never publishes and none is answered twice.
        let publishable = state.creation.as_ref().is_some_and(|latest| {
            latest.planned.attempt_id == attempt_id && latest.accepts_waiters && !latest.waiters.is_empty()
        }) && !state.shutdown_requested;
        if !publishable {
            let error = state.last_failure.clone().unwrap_or_else(|| {
                TrailError::new(TrailErrorCode::Cancelled, "The Session was invalidated while it was created.")
            });
            for waiter in Self::take_current_creation_waiters(&mut state, attempt_id) {
                let _ = waiter.sender.send(Err(error.clone()));
            }
            state.creation = None;
            let terminal_reason = if state.shutdown_requested {
                state.shutdown_terminal_reason
            } else {
                RuntimeLifecycleTerminalReason::Cancelled
            };
            let mut retirement = StartRetirement::new(
                token,
                connection,
                planned.created_at,
                error,
                planned.correlation_id.clone(),
                terminal_reason,
            );
            retirement.application_context = application_context;
            self.start_retirement(&mut state, retirement);
            return;
        }

        let Some(latest) = state.creation.take() else { return };
        let mut waiters: Vec<(String, CreationWaiter)> = latest.waiters.into_iter().collect();
        waiters.sort_by(|a, b| a.0.cmp(&b.0));
        let mut leases = std::collections::HashMap::new();
        let mut grants = Vec::new();
        let mut acquisitions = Vec::new();
        for (_, waiter) in waiters {
            let lease_id = self.make_id("lease");
            let acquired_at = self.clock.now();
            let owner = SessionOwnerSnapshot {
                owner_id: waiter.owner_id.clone(),
                client_kind: waiter.owner.client_kind,
                client_instance_id: waiter.owner.client_instance_id.clone(),
                operation: waiter.owner.operation.clone(),
                correlation_id: waiter.owner.correlation_id.clone(),
                acquired_monotonic_nanoseconds: acquired_at,
                client_name: waiter.owner.client_name.clone(),
                lease_id: Some(lease_id.clone()),
            };
            let identity = LeaseIdentity {
                selection: ApplicationSelectionKey::of(&owner),
                token: token.clone(),
                lease_id: lease_id.clone(),
            };
            let record = LeaseRecord { lease_id: lease_id.clone(), owner };
            leases.insert(lease_id, record.clone());
            acquisitions.push((record, waiter.requested_at));
            grants.push((waiter.sender, identity));
        }

        let retained = leases.values().any(|lease| !self.is_passive(&state, lease.owner.client_kind));
        let idle_since = if retained { None } else { Some(self.clock.now()) };
        state.ready = Some(ReadyContext {
            token: token.clone(),
            connection,
            application_context,
            created_at: planned.created_at,
            leases,
            claims: Default::default(),
            long_operations: Default::default(),
            idle_since,
            health: SessionHealth::Healthy,
            confirmed_effects: HashSet::new(),
        });
        self.transition(
            &mut state,
            Phase::Ready,
            TransitionRecord {
                session_id: Some(token.session_id.clone()),
                generation: Some(token.ordinal),
                correlation_id: planned.correlation_id.clone(),
                owner: planned.initiating_owner.clone(),
                terminal: Some(RuntimeLifecycleTerminal::new(RuntimeLifecycleTerminalReason::SetupCompleted)),
                ..TransitionRecord::default()
            },
        );
        // Passive companions see the generation as soon as it is ready (after the restore ledger),
        // before any owner is handed the Session; nothing separates this from the publication.
        self.generation_hub.publish(PassiveSessionAccess::new(self.arc(), token.clone()));
        for (record, requested_at) in &acquisitions {
            let emitted_at = self.clock.now();
            self.record_lease_change(
                SessionLeaseChangeKind::Acquired,
                record,
                record.owner.acquired_monotonic_nanoseconds,
            );
            let mut event =
                LifecycleRecord::new(RuntimeLifecycleTransition::LeaseAcquired, record.owner.correlation_id.clone());
            event.token = Some(token.clone());
            event.timestamp = Some(emitted_at);
            event.duration_nanoseconds = Some(duration(*requested_at, emitted_at));
            event.owner = Some(lifecycle_owner(&record.owner));
            event.lease_id = Some(record.lease_id.clone());
            event.terminal = Some(RuntimeLifecycleTerminal::new(RuntimeLifecycleTerminalReason::LeaseAcquired));
            self.record_lifecycle(event);
        }
        for (sender, identity) in grants {
            let grant = LeaseGrant { access: DeviceSessionAccess::new(self.arc(), identity.clone()), identity };
            if let Err(Ok(unclaimed)) = sender.send(Ok(GrantDelivery::new(grant, self.me.clone()))) {
                // The waiter went away while its lease was granted: the lease ends here.
                let identity = unclaimed.into_unclaimed();
                self.release_in(&mut state, &identity);
            }
        }
    }

    fn cancel_creation_waiter(&self, waiter_id: &str) {
        let mut state = self.lock();
        if state.phase != Phase::Creating {
            return;
        }
        let Some(context) = state.creation.as_mut() else { return };
        if context.waiters.remove(waiter_id).is_none() {
            return;
        }
        if context.waiters.is_empty() {
            context.accepts_waiters = false;
            if let Some(task) = &context.task {
                task.cancel();
            }
        }
    }

    async fn acquire_ready(&self, owner: &SessionOwnerRequest) -> Result<LeaseGrant, ReadyFenceFailure> {
        let (expected, connection) = {
            let state = self.lock();
            let Some(initial) = state.ready.as_ref() else {
                return Err(ReadyFenceFailure::Failed(self.stale_session_error()));
            };
            (initial.token.clone(), initial.connection.clone())
        };
        let requested_at = self.clock.now();
        let owner_id = self.make_id("owner");
        let owner_context = RuntimeLifecycleOwnerContext { owner_id: owner_id.clone(), client_kind: owner.client_kind };

        // The ready connection is authenticated and bound to this generation's boot identity. Its
        // functional ping is the authoritative, low-latency reacquire fence; rediscovery belongs
        // to creation and explicit discovery, not every finite action. A caller that gives up
        // during the fence proves nothing about the device and retires nothing.
        if let Err(failure) = connection.confirm_lease_readiness().await {
            let mut state = self.lock();
            if state.phase == Phase::Ready
                && state.ready.as_ref().map(|context| &context.token) == Some(&expected)
                && !is_contained(&failure)
            {
                let mut retire = Retire::new(
                    failure.clone(),
                    owner.correlation_id.clone(),
                    RuntimeLifecycleTerminalReason::RunnerUnavailable,
                );
                retire.triggering_owner = Some(owner_context);
                self.begin_retirement(&mut state, retire);
                if new_generation_may_recover(&failure) {
                    return Err(ReadyFenceFailure::RetiredGeneration(failure));
                }
            }
            return Err(ReadyFenceFailure::Failed(failure));
        }

        let mut state = self.lock();
        let live = state.phase == Phase::Ready && state.ready.as_ref().map(|context| &context.token) == Some(&expected);
        if state.shutdown_requested || !live {
            if state.shutdown_requested {
                return Err(ReadyFenceFailure::Failed(no_longer_admitting()));
            }
            return Err(ReadyFenceFailure::Failed(self.stale_session_error()));
        }
        let lease_id = self.make_id("lease");
        let acquired_at = self.clock.now();
        let owner_snapshot = SessionOwnerSnapshot {
            owner_id,
            client_kind: owner.client_kind,
            client_instance_id: owner.client_instance_id.clone(),
            operation: owner.operation.clone(),
            correlation_id: owner.correlation_id.clone(),
            acquired_monotonic_nanoseconds: acquired_at,
            client_name: owner.client_name.clone(),
            lease_id: Some(lease_id.clone()),
        };
        let identity = LeaseIdentity {
            selection: ApplicationSelectionKey::of(&owner_snapshot),
            token: expected.clone(),
            lease_id: lease_id.clone(),
        };
        let record = LeaseRecord { lease_id: lease_id.clone(), owner: owner_snapshot };
        let passive = self.is_passive(&state, owner.client_kind);
        if let Some(context) = state.ready.as_mut() {
            context.leases.insert(lease_id.clone(), record.clone());
            if !passive {
                context.idle_since = None;
            }
        }
        drop(state);
        self.record_lease_change(SessionLeaseChangeKind::Acquired, &record, acquired_at);
        let mut event = LifecycleRecord::new(RuntimeLifecycleTransition::LeaseAcquired, owner.correlation_id.clone());
        event.token = Some(expected);
        event.timestamp = Some(acquired_at);
        event.duration_nanoseconds = Some(duration(requested_at, acquired_at));
        event.owner = Some(owner_context);
        event.lease_id = Some(lease_id);
        event.terminal = Some(RuntimeLifecycleTerminal::new(RuntimeLifecycleTerminalReason::LeaseAcquired));
        self.record_lifecycle(event);
        Ok(LeaseGrant { access: DeviceSessionAccess::new(self.arc(), identity.clone()), identity })
    }

    // MARK: - Release

    pub(crate) fn release(&self, lease: &LeaseIdentity) {
        let mut state = self.lock();
        self.release_in(&mut state, lease);
    }

    pub(super) fn release_in(&self, state: &mut SlotState, lease: &LeaseIdentity) {
        let released = match (state.phase, state.ready.as_mut()) {
            (Phase::Ready, Some(context)) if context.token == lease.token => context.leases.remove(&lease.lease_id),
            _ => None,
        };
        let Some(released_lease) = released else {
            state.stale_release_count = state.stale_release_count.wrapping_add(1);
            let retired = state.retired_leases.remove(lease);
            let timestamp = self.clock.now();
            let mut event = LifecycleRecord::new(
                RuntimeLifecycleTransition::LeaseReleaseStale,
                retired
                    .as_ref()
                    .map(|record| record.owner.correlation_id.clone())
                    .unwrap_or_else(|| self.make_id("correlation")),
            );
            event.token = Some(lease.token.clone());
            event.timestamp = Some(timestamp);
            event.duration_nanoseconds =
                retired.as_ref().map(|record| duration(record.owner.acquired_monotonic_nanoseconds, timestamp));
            event.owner = retired.as_ref().map(|record| lifecycle_owner(&record.owner));
            event.lease_id = Some(lease.lease_id.clone());
            event.terminal = Some(terminal(
                RuntimeLifecycleTerminalReason::StaleRelease,
                Some(TrailErrorCode::SessionStale),
                Vec::new(),
                None,
            ));
            self.record_lifecycle(event);
            return;
        };

        let released_at = self.clock.now();
        // A passive lease ending is no activity: the idle time counts from the last one that
        // retains.
        let retained = state.ready.as_ref().is_some_and(|context| self.has_retaining_lease(state, context));
        let released_retained = !self.is_passive(state, released_lease.owner.client_kind);
        let Some(context) = state.ready.as_mut() else { return };
        let mut owned_claims: Vec<ClaimRecord> =
            context.claims.values().filter(|claim| claim.lease_id == lease.lease_id).cloned().collect();
        owned_claims.sort_by(|a, b| a.claim_id.cmp(&b.claim_id));
        for claim in &owned_claims {
            context.claims.remove(&claim.claim_id);
        }
        let mut owned_operations: Vec<super::LongOperationRecord> = context
            .long_operations
            .values()
            .filter(|operation| operation.lease_id == lease.lease_id)
            .cloned()
            .collect();
        owned_operations.sort_by(|a, b| a.operation_id.cmp(&b.operation_id));
        for operation in &owned_operations {
            context.long_operations.remove(&operation.operation_id);
        }
        if !retained && (context.idle_since.is_none() || released_retained) {
            context.idle_since = Some(released_at);
        }
        let token = context.token.clone();
        let no_leases = context.leases.is_empty();
        for operation in &owned_operations {
            (operation.cancel)();
        }
        let owner = lifecycle_owner(&released_lease.owner);
        for claim in &owned_claims {
            let mut event = LifecycleRecord::new(
                RuntimeLifecycleTransition::ClaimReleased,
                released_lease.owner.correlation_id.clone(),
            );
            event.token = Some(token.clone());
            event.timestamp = Some(released_at);
            event.duration_nanoseconds = Some(duration(claim.acquired_at, released_at));
            event.owner = Some(owner.clone());
            event.lease_id = Some(lease.lease_id.clone());
            event.claim = Some(lifecycle_claim(claim));
            event.terminal = Some(RuntimeLifecycleTerminal::new(RuntimeLifecycleTerminalReason::ClaimReleased));
            self.record_lifecycle(event);
        }
        self.record_lease_change(SessionLeaseChangeKind::Released, &released_lease, released_at);
        let mut event = LifecycleRecord::new(
            RuntimeLifecycleTransition::LeaseReleased,
            released_lease.owner.correlation_id.clone(),
        );
        event.token = Some(token);
        event.timestamp = Some(released_at);
        event.duration_nanoseconds = Some(duration(released_lease.owner.acquired_monotonic_nanoseconds, released_at));
        event.owner = Some(owner);
        event.lease_id = Some(lease.lease_id.clone());
        event.terminal = Some(RuntimeLifecycleTerminal::new(RuntimeLifecycleTerminalReason::LeaseReleased));
        self.record_lifecycle(event);
        if no_leases {
            Self::resume_owner_drain_waiters(state);
        }
        self.cancel_pending_mutations(state, lease);
        if state.finite_operation_leases.remove(&lease.lease_id) {
            (self.usage_changed)();
            self.apply_deferred_route_retirement_if_idle(state);
        }
    }

    // MARK: - Ping and connections

    /// `Functional` proves every substrate the Session publishes (an on-demand Runner starts);
    /// `Lease` proves only what a lease needs (`confirm_lease_readiness`), for stream liveness.
    pub(crate) async fn ping(&self, lease: &LeaseIdentity, scope: SessionPingScope) -> TrailResult<SessionPingReceipt> {
        let (token, connection, lease_record) = {
            let state = self.lock();
            let (context, record) = self.ready_lease(&state, lease)?;
            (context.token.clone(), context.connection.clone(), record.clone())
        };
        let started_at = self.clock.now();
        let pinged = match scope {
            SessionPingScope::Functional => connection.ping().await,
            SessionPingScope::Lease => connection.confirm_lease_readiness().await,
        };
        if let Err(error) = pinged {
            // A Runner failure the connection contained leaves the Session alive, and so does the
            // caller giving up: its cancellation says nothing about the device.
            let mut state = self.lock();
            if state.phase == Phase::Ready
                && state.ready.as_ref().map(|context| &context.token) == Some(&token)
                && !is_contained(&error)
            {
                // A disconnected device is said as such, here and by the quarantine after it.
                let reason = if error.is_device_disconnection() {
                    error.clone()
                } else {
                    TrailError::new(TrailErrorCode::RunnerUnavailable, "The Session failed its functional ping.")
                        .retryable(true)
                        .cause(error.code)
                };
                self.begin_retirement(
                    &mut state,
                    Retire::new(
                        reason,
                        lease_record.owner.correlation_id.clone(),
                        RuntimeLifecycleTerminalReason::RunnerUnavailable,
                    )
                    .triggered_by(&lease_record),
                );
            }
            return Err(error);
        }

        let state = self.lock();
        self.ready_lease(&state, lease)?;
        if state.ready.as_ref().map(|context| &context.token) != Some(&token) {
            return Err(self.stale_session_error());
        }
        Ok(SessionPingReceipt {
            session_id: token.session_id.clone(),
            generation: token.ordinal,
            round_trip_nanoseconds: self.clock.now().wrapping_sub(started_at),
        })
    }

    /// Whether the ready connection of `lease`'s generation offers the trait `C`.
    pub(crate) fn offers_platform_connection<C: ?Sized + 'static>(&self, lease: &LeaseIdentity) -> TrailResult<bool> {
        let state = self.lock();
        let (context, _) = self.ready_lease(&state, lease)?;
        Ok(capability_of::<C, _>(&context.connection).is_some())
    }

    /// The ready connection of `lease`'s generation as the trait `C`, with the lease's record.
    pub(super) fn platform_connection<C: ?Sized + 'static>(
        &self,
        lease: &LeaseIdentity,
    ) -> TrailResult<(Arc<C>, GenerationToken, LeaseRecord)> {
        let state = self.lock();
        let (context, record) = self.ready_lease(&state, lease)?;
        let Some(connection) = capability_of::<C, _>(&context.connection) else {
            return Err(platform_connection_unavailable());
        };
        Ok((connection, context.token.clone(), record.clone()))
    }

    pub(crate) async fn with_platform_connection<C, T, F, Fut>(&self, lease: &LeaseIdentity, body: F) -> TrailResult<T>
    where
        C: ?Sized + Send + Sync + 'static,
        F: FnOnce(Arc<C>) -> Fut,
        Fut: Future<Output = TrailResult<T>>,
    {
        let (connection, token, owner) = self.platform_connection::<C>(lease)?;
        let outcome = match body(connection).await {
            Ok(value) => self.validate_completed_output(lease, &token).map(|()| value),
            Err(error) => Err(error),
        };
        outcome.map_err(|error| self.handle_output_failure(error, &token, &owner))
    }

    /// A read through `PassiveSessionAccess`: fenced by the generation token alone, with no lease.
    /// It does not open, keep or extend the Session, does not touch idleness, and a failure is
    /// returned to the caller and never retires the generation.
    pub(crate) async fn with_passive_connection<C, T, F, Fut>(&self, token: &GenerationToken, body: F) -> TrailResult<T>
    where
        C: ?Sized + Send + Sync + 'static,
        T: Send + 'static,
        F: FnOnce(Arc<C>) -> Fut + Send + 'static,
        Fut: Future<Output = TrailResult<T>> + Send + 'static,
    {
        let (connection, call_id, task) = {
            let mut state = self.lock();
            let live = state.phase == Phase::Ready && state.ready.as_ref().map(|context| &context.token) == Some(token);
            let Some(context) = state.ready.as_ref().filter(|_| live) else {
                return Err(self.stale_session_error());
            };
            let Some(connection) = capability_of::<C, _>(&context.connection) else {
                return Err(platform_connection_unavailable());
            };
            state.next_passive_call_id = state.next_passive_call_id.wrapping_add(1);
            let call_id = state.next_passive_call_id;
            let task = tokio::spawn(body(connection.clone()));
            state.passive_calls.insert(call_id, PassiveCall { token: token.clone(), cancel: task.abort_handle() });
            (connection, call_id, task)
        };
        drop(connection);
        let slot = self.me.clone();
        let abort = task.abort_handle();
        let forget = OnDrop::new(move || {
            abort.abort();
            if let Some(slot) = slot.upgrade() {
                slot.lock().passive_calls.remove(&call_id);
            }
        });
        let joined = task.await;
        drop(forget);
        let state = self.lock();
        let live = state.phase == Phase::Ready && state.ready.as_ref().map(|context| &context.token) == Some(token);
        match joined {
            Err(joined) if joined.is_panic() => std::panic::resume_unwind(joined.into_panic()),
            _ if !live => Err(self.stale_session_error()),
            Ok(Ok(value)) => Ok(value),
            // No retirement here, whatever the failure: a lost device reaches the Runtime through
            // its own liveness.
            Ok(Err(error)) => Err(error),
            Err(_) => Err(cancellation_error()),
        }
    }

    pub(super) fn cancel_passive_calls(state: &mut SlotState, token: &GenerationToken) {
        let ids: Vec<u64> =
            state.passive_calls.iter().filter(|(_, call)| call.token == *token).map(|(id, _)| *id).collect();
        for id in ids {
            if let Some(call) = state.passive_calls.remove(&id) {
                call.cancel.abort();
            }
        }
    }

    /// Fails like a lost generation when an output read failed for a reason that retires it.
    pub(super) fn handle_output_failure(
        &self,
        error: TrailError,
        token: &GenerationToken,
        owner: &LeaseRecord,
    ) -> TrailError {
        let mut state = self.lock();
        if state.phase != Phase::Ready
            || state.ready.as_ref().map(|context| &context.token) != Some(token)
            || is_contained(&error)
        {
            return error;
        }
        let retires = match error.code {
            TrailErrorCode::RunnerUnavailable
            | TrailErrorCode::RunnerIncompatible
            | TrailErrorCode::ProtocolMismatch
            | TrailErrorCode::Timeout
            | TrailErrorCode::Cancelled => true,
            _ => error.is_device_disconnection(),
        };
        if retires {
            self.begin_retirement(
                &mut state,
                Retire::new(
                    error.clone(),
                    owner.owner.correlation_id.clone(),
                    RuntimeLifecycleTerminalReason::RunnerUnavailable,
                )
                .triggered_by(owner),
            );
        }
        error
    }

    // MARK: - Claims

    pub(crate) fn acquire_claim(&self, kind: SessionClaimKind, lease: &LeaseIdentity) -> TrailResult<String> {
        let mut state = self.lock();
        let (context, record) = self.ready_lease(&state, lease)?;
        let owner = record.owner.clone();
        let mut holders: Vec<&ClaimRecord> = context.claims.values().filter(|claim| claim.kind == kind).collect();
        if !holders.is_empty() {
            holders.sort_by(|a, b| a.owner_id.cmp(&b.owner_id));
            let mut error = TrailError::new(
                TrailErrorCode::ClaimConflict,
                "The requested Session claim conflicts with an existing holder.",
            );
            for holder in holders {
                error = error.detail("holderOwnerId", holder.owner_id.as_str());
            }
            return Err(error);
        }
        let token = context.token.clone();
        let claim_id = self.make_id("claim");
        let acquired_at = self.clock.now();
        let claim = ClaimRecord {
            claim_id: claim_id.clone(),
            kind,
            lease_id: lease.lease_id.clone(),
            owner_id: owner.owner_id.clone(),
            acquired_at,
        };
        if let Some(context) = state.ready.as_mut() {
            context.claims.insert(claim_id.clone(), claim.clone());
        }
        let mut event = LifecycleRecord::new(RuntimeLifecycleTransition::ClaimAcquired, owner.correlation_id.clone());
        event.token = Some(token);
        event.timestamp = Some(acquired_at);
        event.duration_nanoseconds = Some(0);
        event.owner = Some(lifecycle_owner(&owner));
        event.lease_id = Some(lease.lease_id.clone());
        event.claim = Some(lifecycle_claim(&claim));
        event.terminal = Some(RuntimeLifecycleTerminal::new(RuntimeLifecycleTerminalReason::ClaimAcquired));
        self.record_lifecycle(event);
        Ok(claim_id)
    }

    pub(crate) fn release_claim(&self, claim_id: &str, lease: &LeaseIdentity) {
        let mut state = self.lock();
        let Ok((context, record)) = self.ready_lease(&state, lease) else { return };
        let Some(claim) = context.claims.get(claim_id).filter(|claim| claim.lease_id == lease.lease_id).cloned() else {
            return;
        };
        let owner = record.owner.clone();
        let token = context.token.clone();
        if let Some(context) = state.ready.as_mut() {
            context.claims.remove(claim_id);
        }
        let released_at = self.clock.now();
        let mut event = LifecycleRecord::new(RuntimeLifecycleTransition::ClaimReleased, owner.correlation_id.clone());
        event.token = Some(token);
        event.timestamp = Some(released_at);
        event.duration_nanoseconds = Some(duration(claim.acquired_at, released_at));
        event.owner = Some(lifecycle_owner(&owner));
        event.lease_id = Some(lease.lease_id.clone());
        event.claim = Some(lifecycle_claim(&claim));
        event.terminal = Some(RuntimeLifecycleTerminal::new(RuntimeLifecycleTerminalReason::ClaimReleased));
        self.record_lifecycle(event);
    }

    // MARK: - Idle and invalidation

    /// Ends the generation when no client has used it for `idle_retention_nanoseconds`. One that
    /// would undo a change by ending (a simulated location) is still in use: whoever asked for the
    /// change has not taken it back.
    pub(crate) fn retire_if_idle(&self, now: u64) {
        let Some((session_id, connection)) = ({
            let state = self.lock();
            self.idle_generation(&state, now)
                .map(|context| (context.token.session_id.clone(), context.connection.clone()))
        }) else {
            return;
        };
        // Read with the slot unlocked: the ledger is a file.
        let undoes_changes = capability_of::<dyn DeviceRestoring, _>(&connection).is_some_and(|restoring| {
            restoring.undoes_changes_of_its_own() || self.restore.undoes_at_the_end_of(&session_id)
        });
        if undoes_changes {
            return;
        }
        let mut state = self.lock();
        // A client may have come meanwhile.
        if self.idle_generation(&state, now).is_none_or(|context| context.token.session_id != session_id) {
            return;
        }
        let correlation_id = self.make_id("correlation");
        self.begin_retirement(
            &mut state,
            Retire::new(
                TrailError::new(TrailErrorCode::Cancelled, "The idle Session was retired."),
                correlation_id,
                RuntimeLifecycleTerminalReason::IdleRetentionExpired,
            ),
        );
    }

    /// The ready generation, when nothing uses it and nothing has for `idle_retention_nanoseconds`.
    fn idle_generation<'a>(&self, state: &'a SlotState, now: u64) -> Option<&'a ReadyContext> {
        // Work in flight on a passive lease ends before the generation does.
        if state.phase != Phase::Ready || !state.finite_operation_leases.is_empty() {
            return None;
        }
        state.ready.as_ref().filter(|context| {
            !self.has_retaining_lease(state, context)
                && context.claims.is_empty()
                && context.long_operations.is_empty()
                && context.idle_since.is_some_and(|idle_since| {
                    now >= idle_since && now - idle_since >= self.policy.idle_retention_nanoseconds
                })
        })
    }

    pub(crate) fn invalidate(&self, reason: TrailError) {
        let mut state = self.lock();
        self.invalidate_in(&mut state, reason);
    }

    pub(super) fn invalidate_in(&self, state: &mut SlotState, reason: TrailError) {
        match state.phase {
            Phase::Ready => {
                let correlation_id = self.make_id("correlation");
                let terminal_reason = terminal_reason(&reason);
                self.begin_retirement(state, Retire::new(reason, correlation_id, terminal_reason));
            }
            Phase::Creating => {
                if state.creation.is_none() {
                    return;
                }
                state.last_failure = Some(reason.clone());
                if let Some(context) = state.creation.as_mut() {
                    context.accepts_waiters = false;
                    if let Some(task) = &context.task {
                        task.cancel();
                    }
                    for (_, waiter) in context.waiters.drain() {
                        let _ = waiter.sender.send(Err(reason.clone()));
                    }
                }
            }
            Phase::Vacant | Phase::Retiring | Phase::Quarantined | Phase::Closed => {
                state.last_failure = Some(reason);
            }
        }
    }

    /// Ends the live generation because a better route of the same device is usable (the cable
    /// plugged in under a Wi‑Fi Session) so the next lease opens on it. Only a ready Session moves;
    /// while an input mutation runs or waits the retirement is remembered and applied when they
    /// drain. Observation and stream leases do not hold it back: they are long-lived and reconnect
    /// on their own.
    pub(crate) fn retire_for_preferred_route(&self, reason: TrailError) {
        let mut state = self.lock();
        if state.phase != Phase::Ready {
            return;
        }
        if !Self::is_idle_for_route_move(&state) {
            if state.deferred_route_retirement.is_none() {
                state.deferred_route_retirement = Some(reason);
            }
            return;
        }
        self.invalidate_in(&mut state, reason);
    }

    /// Marks `lease` as carrying one finite operation until it is released: a route move waits for
    /// it.
    pub(crate) fn mark_finite_operation(&self, lease: &LeaseIdentity) {
        let mut state = self.lock();
        if self.ready_lease(&state, lease).is_err() {
            return;
        }
        state.finite_operation_leases.insert(lease.lease_id.clone());
        (self.usage_changed)();
    }

    fn is_idle_for_route_move(state: &SlotState) -> bool {
        state.running_mutation.is_none() && state.mutation_queue.is_empty() && state.finite_operation_leases.is_empty()
    }

    /// Applies a remembered preferred-route retirement once no mutation runs or waits and no
    /// finite operation is in flight.
    pub(super) fn apply_deferred_route_retirement_if_idle(&self, state: &mut SlotState) {
        if state.deferred_route_retirement.is_none()
            || state.phase != Phase::Ready
            || !Self::is_idle_for_route_move(state)
        {
            return;
        }
        if let Some(reason) = state.deferred_route_retirement.take() {
            self.invalidate_in(state, reason);
        }
    }

    /// Retires `lease`'s generation, after the mutation it runs when it runs one.
    pub(crate) fn invalidate_lease(&self, reason: TrailError, lease: &LeaseIdentity) {
        let mut state = self.lock();
        let running_is_lease = state.running_mutation.as_ref().is_some_and(|running| running.lease() == lease);
        let applies = state.phase == Phase::Ready
            && state.ready.as_ref().is_some_and(|context| {
                context.token == lease.token && (context.leases.contains_key(&lease.lease_id) || running_is_lease)
            });
        if !applies {
            return;
        }
        if running_is_lease {
            if state.deferred_invalidation.is_none() {
                state.deferred_invalidation = Some(DeferredInvalidation { lease: lease.clone(), reason });
            }
            return;
        }
        self.invalidate_in(&mut state, reason);
    }

    // MARK: - Retirement

    pub(super) fn begin_retirement(&self, state: &mut SlotState, retire: Retire) {
        // Why a Session ends is the first question when the mirror reconnects or the Runner dies.
        // The reason and the code are Trail's and always written. The message and the details are
        // text, which can repeat what the app showed: a release build hides them.
        let details = retire
            .reason
            .details
            .iter()
            .map(|detail| format!("{}={}", detail.key, detail.value))
            .collect::<Vec<_>>()
            .join(",");
        let fields = [
            ("device", LogValue::public(self.device_id.clone())),
            ("reason", LogValue::public(retire.terminal_reason.as_str())),
            ("error.code", LogValue::public(retire.reason.code)),
            ("message", LogValue::private(&retire.reason.message)),
            ("details", LogValue::private(&details)),
        ];
        if retire.expected {
            LOG.debug("Session retiring (expected USB reconfiguration)", &fields);
        } else {
            LOG.notice("Session retiring", &fields);
        }
        if state.phase != Phase::Ready || state.ready.is_none() {
            return;
        }
        if retire.reason.is_device_disconnection() {
            state.device_left_since_last_generation = true;
        }
        state.last_failure = Some(retire.reason.clone());
        state.deferred_invalidation = None;
        state.deferred_route_retirement = None;
        state.finite_operation_leases.clear();
        let stale = self.stale_session_error();
        self.cancel_all_mutations(state, stale);
        Self::resume_owner_drain_waiters(state);
        let Some(context) = state.ready.take() else { return };
        for operation in context.long_operations.values() {
            match &operation.retire {
                Some(retire_operation) => retire_operation(retire.reason.clone(), retire.terminal_reason),
                None => (operation.cancel)(),
            }
        }
        for (lease_id, record) in &context.leases {
            state.retired_leases.insert(
                LeaseIdentity {
                    selection: ApplicationSelectionKey::of(&record.owner),
                    token: context.token.clone(),
                    lease_id: lease_id.clone(),
                },
                record.clone(),
            );
        }
        let mut start = StartRetirement::new(
            context.token.clone(),
            context.connection.clone(),
            context.created_at,
            retire.reason.clone(),
            retire.correlation_id.clone(),
            retire.terminal_reason,
        );
        start.triggering_owner = retire
            .triggering_owner
            .clone()
            .or_else(|| retire.triggering_lease.as_ref().map(|lease| lifecycle_owner(&lease.owner)));
        start.triggering_lease_id = retire.triggering_lease.as_ref().map(|lease| lease.lease_id.clone());
        start.application_context = context.application_context.clone();
        start.no_later_than = retire.no_later_than;
        let retired_at = self.start_retirement(state, start);
        let ended = |reason: &Retire| {
            Some(terminal(reason.terminal_reason, Some(reason.reason.code), reason.reason.causes.clone(), None))
        };
        let mut claims: Vec<&ClaimRecord> = context.claims.values().collect();
        claims.sort_by(|a, b| a.claim_id.cmp(&b.claim_id));
        for claim in claims {
            let Some(lease) = context.leases.get(&claim.lease_id) else { continue };
            let mut event =
                LifecycleRecord::new(RuntimeLifecycleTransition::ClaimReleased, lease.owner.correlation_id.clone());
            event.token = Some(context.token.clone());
            event.timestamp = Some(retired_at);
            event.duration_nanoseconds = Some(duration(claim.acquired_at, retired_at));
            event.owner = Some(lifecycle_owner(&lease.owner));
            event.lease_id = Some(lease.lease_id.clone());
            event.claim = Some(lifecycle_claim(claim));
            event.terminal = ended(&retire);
            self.record_lifecycle(event);
        }
        let mut leases: Vec<&LeaseRecord> = context.leases.values().collect();
        leases.sort_by(|a, b| a.lease_id.cmp(&b.lease_id));
        for lease in leases {
            self.record_lease_change(SessionLeaseChangeKind::Released, lease, retired_at);
            let mut event =
                LifecycleRecord::new(RuntimeLifecycleTransition::LeaseReleased, lease.owner.correlation_id.clone());
            event.token = Some(context.token.clone());
            event.timestamp = Some(retired_at);
            event.duration_nanoseconds = Some(duration(lease.owner.acquired_monotonic_nanoseconds, retired_at));
            event.owner = Some(lifecycle_owner(&lease.owner));
            event.lease_id = Some(lease.lease_id.clone());
            event.terminal = ended(&retire);
            self.record_lifecycle(event);
        }
    }

    fn start_retirement(&self, state: &mut SlotState, start: StartRetirement) -> u64 {
        state.last_failure = Some(start.reason.clone());
        // Fence passive access and tell companions BEFORE the teardown (`sessionEnd`, connection
        // shutdown) starts; calls in flight are aborted, not waited for. A generation that never
        // reached ready was never published, so this is then a no-op.
        self.generation_hub.end(&start.token.device_id, &start.token.session_id, start.token.ordinal);
        Self::cancel_passive_calls(state, &start.token);
        let started_at = self.clock.now();
        let policy_deadline = runtime_deadline(self.policy.retirement_deadline_nanoseconds, self.clock.as_ref());
        let deadline = start.no_later_than.map_or(policy_deadline, |shutdown| shutdown.min(policy_deadline));
        state.retirement = Some(RetirementContext {
            token: start.token.clone(),
            created_at: start.created_at,
            started_at,
            deadline,
            correlation_id: start.correlation_id.clone(),
            trigger_error: start.reason.clone(),
            triggering_owner: start.triggering_owner.clone(),
            task: None,
        });
        self.transition(
            state,
            Phase::Retiring,
            TransitionRecord {
                session_id: Some(start.token.session_id.clone()),
                generation: Some(start.token.ordinal),
                correlation_id: start.correlation_id.clone(),
                timestamp: Some(started_at),
                owner: start.triggering_owner.clone(),
                lease_id: start.triggering_lease_id.clone(),
                terminal: Some(terminal(
                    start.terminal_reason,
                    Some(start.reason.code),
                    start.reason.causes.clone(),
                    None,
                )),
            },
        );
        let slot = self.me.clone();
        let clock = self.clock.clone();
        let restore = self.restore.clone();
        let token = start.token;
        let connection = start.connection;
        let application_context = start.application_context;
        let task = SlotTask::spawn(move |cancel| async move {
            if let Some(application_context) = application_context {
                application_context.stop().await;
            }
            // Before the connection goes: the `Session` entries of this Session. A connection
            // already gone leaves them for the next acquisition.
            if let Some(restoring) = capability_of::<dyn DeviceRestoring, _>(&connection) {
                restore
                    .apply(DeviceRestoreMoment::SessionEnd { session_id: token.session_id.clone() }, restoring)
                    .await;
            }
            let report = shutdown_connection(connection, &token, deadline, &clock, Some(&cancel)).await;
            if let Some(slot) = slot.upgrade() {
                slot.finish_retirement(&token, report);
            }
        });
        if let Some(retirement) = state.retirement.as_mut() {
            retirement.task = Some(task);
        }
        started_at
    }

    fn finish_retirement(&self, token: &GenerationToken, report: SessionTeardownReport) {
        let mut state = self.lock();
        if state.phase != Phase::Retiring || state.retirement.as_ref().map(|context| &context.token) != Some(token) {
            return;
        }
        state.cleanup_failures.extend(report.failures.iter().cloned());
        let Some(context) = state.retirement.take() else { return };
        let failure_codes: Vec<TrailErrorCode> = report.failures.iter().map(|failure| failure.code).collect();
        if report.resource_absence_proven {
            let destination = if state.shutdown_requested { Phase::Closed } else { Phase::Vacant };
            self.transition(
                &mut state,
                destination,
                TransitionRecord {
                    session_id: Some(token.session_id.clone()),
                    generation: Some(token.ordinal),
                    correlation_id: context.correlation_id.clone(),
                    owner: context.triggering_owner.clone(),
                    terminal: Some(terminal(
                        RuntimeLifecycleTerminalReason::CleanupProven,
                        report.failures.first().map(|failure| failure.code),
                        failure_codes,
                        Some(true),
                    )),
                    ..TransitionRecord::default()
                },
            );
            if destination == Phase::Vacant {
                // Everything up to here is proven gone: no later shutdown answers for it.
                state.cleanup_failures.clear();
                Self::resume_transition_waiters(&mut state);
            } else {
                let error = state.shutdown_error.clone().unwrap_or_else(daemon_shut_down);
                Self::fail_transition_waiters(&mut state, &error);
            }
            return;
        }
        // A generation retired because its physical device was disconnected cannot prove the guest
        // side gone (it is out of reach): say so, not a Runner failure. The next generation's setup
        // retires what it left on the device.
        let mut failure = if context.trigger_error.is_device_disconnection() {
            let mut failure =
                TrailError::new(context.trigger_error.code, context.trigger_error.message.clone()).retryable(true);
            failure.details = context.trigger_error.details.clone();
            failure
        } else {
            TrailError::new(TrailErrorCode::RunnerUnavailable, "Session teardown could not prove resource absence.")
                .retryable(true)
        };
        failure.causes = failure_codes;
        state.quarantine = Some(QuarantineContext {
            planned: PlannedGeneration {
                attempt_id: self.make_id("retired"),
                session_id: token.session_id.clone(),
                ordinal: token.ordinal,
                created_at: context.created_at,
                correlation_id: context.correlation_id.clone(),
                initiating_owner: context.triggering_owner.clone(),
            },
            token: Some(token.clone()),
            failure: failure.clone(),
            correlation_id: context.correlation_id.clone(),
            recovery_deadline: None,
            recovery_correlation_id: None,
            recovery_started_at: None,
            recovery_task: None,
        });
        self.transition(
            &mut state,
            Phase::Quarantined,
            TransitionRecord {
                session_id: Some(token.session_id.clone()),
                generation: Some(token.ordinal),
                correlation_id: context.correlation_id.clone(),
                owner: context.triggering_owner.clone(),
                terminal: Some(terminal(
                    RuntimeLifecycleTerminalReason::CleanupUncertain,
                    Some(failure.code),
                    failure.causes.clone(),
                    Some(false),
                )),
                ..TransitionRecord::default()
            },
        );
        // Acquires already waiting on retirement must observe quarantine and initiate its
        // proof-of-absence recovery instead of failing before recovery gets a chance to run.
        Self::resume_transition_waiters(&mut state);
    }

    // MARK: - Transitions and quarantine

    fn register_transition_waiter(
        &self,
        state: &mut SlotState,
        correlation_id: &str,
    ) -> (String, oneshot::Receiver<Result<(), TrailError>>) {
        let waiter_id = self.make_id("transition");
        let (sender, receiver) = oneshot::channel();
        state.transition_waiters.insert(waiter_id.clone(), sender);
        if state.phase == Phase::Quarantined {
            self.start_quarantine_recovery_if_needed(state, correlation_id.to_owned());
        }
        (waiter_id, receiver)
    }

    async fn await_transition(
        &self,
        waiter_id: String,
        receiver: oneshot::Receiver<Result<(), TrailError>>,
    ) -> TrailResult<()> {
        let slot = self.me.clone();
        let cancelled = OnDrop::new(move || {
            if let Some(slot) = slot.upgrade() {
                slot.lock().transition_waiters.remove(&waiter_id);
            }
        });
        let answer = receiver.await;
        cancelled.disarm();
        match answer {
            Ok(answer) => answer,
            Err(_) => Err(self.stale_session_error()),
        }
    }

    pub(super) fn start_quarantine_recovery_if_needed(&self, state: &mut SlotState, correlation_id: String) {
        if state.phase != Phase::Quarantined {
            return;
        }
        let Some(context) = state.quarantine.as_ref().filter(|context| context.recovery_task.is_none()) else { return };
        let token = context.token.clone();
        let session_id = context.planned.session_id.clone();
        let generation = context.planned.ordinal;
        let initiating_owner = context.planned.initiating_owner.clone();
        let deadline = runtime_deadline(self.policy.retirement_deadline_nanoseconds, self.clock.as_ref());
        let started_at = self.clock.now();
        let adapter = self.adapter.clone();
        let device_id = self.device_id.clone();
        let clock = self.clock.clone();
        let slot = self.me.clone();
        let task = SlotTask::spawn(move |cancel| async move {
            let recovered_device = device_id.clone();
            let recovering = async move { adapter.recover_session_absence(&recovered_device).await };
            let report = match deadline_unless_cancelled(deadline, &clock, Some(&cancel), recovering).await {
                RuntimeDeadlineOutcome::Completed(report) => report,
                RuntimeDeadlineOutcome::TimedOut => SessionTeardownReport::new(
                    false,
                    vec![CleanupFailure::new(
                        device_id.as_str(),
                        TrailErrorCode::Timeout,
                        "Session recovery exceeded its retirement deadline.",
                    )],
                ),
            };
            if let Some(slot) = slot.upgrade() {
                slot.finish_quarantine_recovery(report);
            }
        });
        if let Some(context) = state.quarantine.as_mut() {
            context.recovery_deadline = Some(deadline);
            context.recovery_correlation_id = Some(correlation_id.clone());
            context.recovery_started_at = Some(started_at);
            context.recovery_task = Some(task);
        }
        let mut event = LifecycleRecord::new(RuntimeLifecycleTransition::QuarantineRecoveryStarted, correlation_id);
        event.token = token;
        event.session_id = Some(session_id);
        event.generation = Some(generation);
        event.timestamp = Some(started_at);
        event.duration_nanoseconds = Some(duration(state.phase_entered_at, started_at));
        event.owner = initiating_owner;
        self.record_lifecycle(event);
    }

    fn finish_quarantine_recovery(&self, report: SessionTeardownReport) {
        let mut state = self.lock();
        if state.phase != Phase::Quarantined || state.quarantine.is_none() {
            return;
        }
        state.cleanup_failures.extend(report.failures.iter().cloned());
        let finished_at = self.clock.now();
        let Some(context) = state.quarantine.as_ref() else { return };
        let correlation_id = context.recovery_correlation_id.clone().unwrap_or_else(|| context.correlation_id.clone());
        let failure_codes: Vec<TrailErrorCode> = report.failures.iter().map(|failure| failure.code).collect();
        let ended = terminal(
            if report.resource_absence_proven {
                RuntimeLifecycleTerminalReason::RecoveryProven
            } else {
                RuntimeLifecycleTerminalReason::RecoveryFailed
            },
            report.failures.first().map(|failure| failure.code).or(if report.resource_absence_proven {
                None
            } else {
                Some(context.failure.code)
            }),
            failure_codes.clone(),
            Some(report.resource_absence_proven),
        );
        let mut event =
            LifecycleRecord::new(RuntimeLifecycleTransition::QuarantineRecoveryFinished, correlation_id.clone());
        event.token = context.token.clone();
        event.session_id = Some(context.planned.session_id.clone());
        event.generation = Some(context.planned.ordinal);
        event.timestamp = Some(finished_at);
        event.duration_nanoseconds = context.recovery_started_at.map(|started_at| duration(started_at, finished_at));
        event.owner = context.planned.initiating_owner.clone();
        event.terminal = Some(ended.clone());
        self.record_lifecycle(event);
        if report.resource_absence_proven {
            let Some(context) = state.quarantine.take() else { return };
            let destination = if state.shutdown_requested { Phase::Closed } else { Phase::Vacant };
            self.transition(
                &mut state,
                destination,
                TransitionRecord {
                    session_id: Some(context.planned.session_id.clone()),
                    generation: Some(context.planned.ordinal),
                    correlation_id,
                    timestamp: Some(finished_at),
                    owner: context.planned.initiating_owner.clone(),
                    terminal: Some(ended),
                    ..TransitionRecord::default()
                },
            );
            if destination == Phase::Vacant {
                // Everything up to here is proven gone: no later shutdown answers for it.
                state.cleanup_failures.clear();
                Self::resume_transition_waiters(&mut state);
            } else {
                Self::fail_transition_waiters(&mut state, &context.failure);
            }
            return;
        }
        let failure = {
            let Some(context) = state.quarantine.as_mut() else { return };
            context.recovery_deadline = None;
            context.recovery_correlation_id = None;
            context.recovery_started_at = None;
            context.recovery_task = None;
            // A disconnect quarantine whose device is back but still cannot prove absence fails
            // for the recovery's own cause: "reconnect it" no longer helps.
            if context.failure.is_device_disconnection()
                && !report.failures.iter().any(|failure| failure.code == TrailErrorCode::DeviceNotReady)
            {
                let mut failure = TrailError::new(
                    TrailErrorCode::RunnerUnavailable,
                    "Session teardown could not prove resource absence.",
                )
                .retryable(true);
                failure.causes = failure_codes;
                context.failure = failure;
            }
            context.failure.clone()
        };
        if self.surrender_still_wanted(&mut state) {
            self.give_ownership_back(&mut state);
        }
        Self::fail_transition_waiters(&mut state, &failure);
    }

    pub(super) fn resume_transition_waiters(state: &mut SlotState) {
        for (_, waiter) in state.transition_waiters.drain() {
            let _ = waiter.send(Ok(()));
        }
    }

    pub(super) fn fail_transition_waiters(state: &mut SlotState, error: &TrailError) {
        for (_, waiter) in state.transition_waiters.drain() {
            let _ = waiter.send(Err(error.clone()));
        }
    }

    // MARK: - Shutdown

    /// Lets a ready connection put back what Trail changed before the daemon stops.
    pub(crate) async fn prepare_for_runtime_shutdown(&self) {
        let connection = {
            let state = self.lock();
            if state.phase != Phase::Ready {
                return;
            }
            let Some(context) = state.ready.as_ref() else { return };
            context.connection.clone()
        };
        if let Some(preparing) = capability_of::<dyn RuntimeShutdownPreparingConnection, _>(&connection) {
            preparing.prepare_for_runtime_shutdown().await;
        }
        // Every entry of this process, while the connection still answers.
        if let Some(restoring) = capability_of::<dyn DeviceRestoring, _>(&connection) {
            self.restore.apply(DeviceRestoreMoment::RuntimeShutdown, restoring).await;
        }
    }

    pub(crate) async fn shutdown(
        &self,
        error: TrailError,
        terminal_reason: RuntimeLifecycleTerminalReason,
    ) -> Vec<CleanupFailure> {
        let drain = {
            let mut state = self.lock();
            if state.phase == Phase::Closed {
                return state.cleanup_failures.clone();
            }
            state.shutdown_requested = true;
            state.shutdown_error = Some(error.clone());
            state.shutdown_terminal_reason = terminal_reason;
            if state.phase == Phase::Creating
                && let Some(context) = state.creation.as_mut()
            {
                context.accepts_waiters = false;
                if let Some(task) = &context.task {
                    task.cancel();
                }
                for (_, waiter) in context.waiters.drain() {
                    let _ = waiter.sender.send(Err(error.clone()));
                }
            }
            state.phase == Phase::Ready && state.ready.as_ref().is_some_and(|context| !context.leases.is_empty())
        };

        if drain {
            let owner_drain_deadline =
                runtime_deadline(self.policy.shutdown_owner_drain_nanoseconds, self.clock.as_ref());
            let slot = self.arc();
            let drained = with_runtime_deadline(owner_drain_deadline, self.clock.clone(), async move {
                slot.wait_for_owners_to_drain().await
            })
            .await;
            if drained == RuntimeDeadlineOutcome::TimedOut {
                self.lock().cleanup_failures.push(CleanupFailure::new(
                    self.device_id.as_str(),
                    TrailErrorCode::Timeout,
                    "Session owners did not drain before shutdown.",
                ));
            }
        }

        let teardown_deadline = runtime_deadline(self.policy.shutdown_slot_teardown_nanoseconds, self.clock.as_ref());

        let creating = {
            let state = self.lock();
            if state.phase == Phase::Creating {
                state.creation.as_ref().and_then(|context| context.task.clone())
            } else {
                None
            }
        };
        if let Some(task) = creating {
            let waited = task.clone();
            let outcome =
                with_runtime_deadline(teardown_deadline, self.clock.clone(), async move { waited.value().await }).await;
            if outcome == RuntimeDeadlineOutcome::TimedOut {
                task.cancel();
                self.lock().cleanup_failures.push(self.slot_teardown_timeout_failure());
                self.close_for_shutdown().await;
                return self.lock().cleanup_failures.clone();
            }
        }

        let retiring = {
            let mut state = self.lock();
            if state.phase == Phase::Ready {
                let correlation_id = self.make_id("correlation");
                let mut retire = Retire::new(error.clone(), correlation_id, terminal_reason);
                retire.no_later_than = Some(teardown_deadline);
                self.begin_retirement(&mut state, retire);
            }
            if state.phase == Phase::Retiring {
                state.retirement.as_ref().and_then(|context| context.task.clone().map(|task| (task, context.deadline)))
            } else {
                None
            }
        };
        if let Some((task, deadline)) = retiring {
            if deadline <= teardown_deadline {
                task.value().await;
            } else {
                let waited = task.clone();
                let outcome =
                    with_runtime_deadline(teardown_deadline, self.clock.clone(), async move { waited.value().await })
                        .await;
                if outcome == RuntimeDeadlineOutcome::TimedOut {
                    task.cancel();
                    task.value().await;
                    self.lock().cleanup_failures.push(self.slot_teardown_timeout_failure());
                    self.close_for_shutdown().await;
                    return self.lock().cleanup_failures.clone();
                }
            }
        }

        let recovering = {
            let state = self.lock();
            if state.phase == Phase::Quarantined {
                Some(
                    state
                        .quarantine
                        .as_ref()
                        .and_then(|context| context.recovery_task.clone().zip(context.recovery_deadline)),
                )
            } else {
                None
            }
        };
        if let Some(recovery) = recovering {
            if let Some((task, recovery_deadline)) = recovery {
                if recovery_deadline <= teardown_deadline {
                    task.value().await;
                } else {
                    let waited = task.clone();
                    let outcome =
                        with_runtime_deadline(
                            teardown_deadline,
                            self.clock.clone(),
                            async move { waited.value().await },
                        )
                        .await;
                    if outcome == RuntimeDeadlineOutcome::TimedOut {
                        task.cancel();
                        self.lock().cleanup_failures.push(self.slot_teardown_timeout_failure());
                        self.close_for_shutdown().await;
                        return self.lock().cleanup_failures.clone();
                    }
                }
            }

            if self.lock().phase == Phase::Quarantined {
                let adapter = self.adapter.clone();
                let device_id = self.device_id.clone();
                let outcome = deadline_unless_cancelled(teardown_deadline, &self.clock, None, async move {
                    adapter.recover_session_absence(&device_id).await
                })
                .await;
                let mut state = self.lock();
                match outcome {
                    RuntimeDeadlineOutcome::Completed(report) => {
                        state.cleanup_failures.extend(report.failures);
                        if !report.resource_absence_proven {
                            state.cleanup_failures.push(CleanupFailure::new(
                                self.device_id.as_str(),
                                TrailErrorCode::RunnerUnavailable,
                                "Shutdown could not prove that quarantined resources are absent.",
                            ));
                        }
                    }
                    RuntimeDeadlineOutcome::TimedOut => {
                        state.cleanup_failures.push(self.slot_teardown_timeout_failure())
                    }
                }
            }
        }

        {
            let mut state = self.lock();
            if state.phase != Phase::Closed && self.clock.now() >= teardown_deadline {
                let timeout = self.slot_teardown_timeout_failure();
                if !state.cleanup_failures.contains(&timeout) {
                    state.cleanup_failures.push(timeout);
                }
            }
        }

        self.close_for_shutdown().await;
        self.lock().cleanup_failures.clone()
    }

    async fn wait_for_owners_to_drain(&self) {
        let (waiter_id, receiver) = {
            let mut state = self.lock();
            if state.phase != Phase::Ready || state.ready.as_ref().is_none_or(|context| context.leases.is_empty()) {
                return;
            }
            let waiter_id = self.make_id("owner-drain");
            let (sender, receiver) = oneshot::channel();
            state.owner_drain_waiters.insert(waiter_id.clone(), sender);
            (waiter_id, receiver)
        };
        let slot = self.me.clone();
        let cancelled = OnDrop::new(move || {
            if let Some(slot) = slot.upgrade() {
                slot.lock().owner_drain_waiters.remove(&waiter_id);
            }
        });
        // A dropped sender also ends the wait: the slot let go of its waiters.
        let _ = receiver.await;
        cancelled.disarm();
    }

    pub(super) fn resume_owner_drain_waiters(state: &mut SlotState) {
        for (_, waiter) in state.owner_drain_waiters.drain() {
            let _ = waiter.send(());
        }
    }

    fn slot_teardown_timeout_failure(&self) -> CleanupFailure {
        CleanupFailure::new(
            self.device_id.as_str(),
            TrailErrorCode::Timeout,
            "Session slot teardown exceeded its shutdown deadline.",
        )
    }

    async fn close_for_shutdown(&self) {
        let application_context = {
            let mut state = self.lock();
            let shutdown_error = state.shutdown_error.clone().unwrap_or_else(daemon_shut_down);
            if let Some(context) = state.creation.as_mut() {
                if let Some(task) = &context.task {
                    task.cancel();
                }
                for (_, waiter) in context.waiters.drain() {
                    let _ = waiter.sender.send(Err(shutdown_error.clone()));
                }
            }
            if let Some(task) = state.retirement.as_ref().and_then(|context| context.task.as_ref()) {
                task.cancel();
            }
            if let Some(task) = state.quarantine.as_ref().and_then(|context| context.recovery_task.as_ref()) {
                task.cancel();
            }
            state.ready.as_ref().and_then(|context| context.application_context.clone())
        };
        if let Some(application_context) = application_context {
            application_context.stop().await;
        }
        let mut state = self.lock();
        let shutdown_error = state.shutdown_error.clone().unwrap_or_else(daemon_shut_down);
        if state.phase != Phase::Closed {
            let (session_id, generation) = Self::current_lifecycle_identity(&state);
            let correlation_id = self.current_lifecycle_correlation_id(&state);
            let codes: Vec<TrailErrorCode> = state.cleanup_failures.iter().map(|failure| failure.code).collect();
            let ended = terminal(state.shutdown_terminal_reason, codes.first().copied(), codes, None);
            self.transition(
                &mut state,
                Phase::Closed,
                TransitionRecord {
                    session_id,
                    generation,
                    correlation_id,
                    terminal: Some(ended),
                    ..TransitionRecord::default()
                },
            );
        }
        state.ready = None;
        state.creation = None;
        state.retirement = None;
        state.quarantine = None;
        state.retired_leases.clear();
        state.deferred_invalidation = None;
        state.deferred_route_retirement = None;
        state.finite_operation_leases.clear();
        Self::fail_transition_waiters(&mut state, &shutdown_error);
        Self::resume_owner_drain_waiters(&mut state);
        let stale = self.stale_session_error();
        self.cancel_all_mutations(&mut state, stale);
    }
}

static RESTORE_LOG: trail_logging::Logger = trail_logging::Logger::new(trail_logging::Area::Runtime, "device-restore");

/// The connection's own teardown until `deadline`; past it (or when the slot task is asked to stop)
/// the report says the teardown ran out of time and proves nothing.
async fn shutdown_connection(
    connection: Arc<dyn DeviceSessionConnection>,
    token: &GenerationToken,
    deadline: u64,
    clock: &SharedClock,
    cancel: Option<&CancellationToken>,
) -> SessionTeardownReport {
    match deadline_unless_cancelled(deadline, clock, cancel, async move { connection.shutdown().await }).await {
        RuntimeDeadlineOutcome::Completed(report) => report,
        RuntimeDeadlineOutcome::TimedOut => SessionTeardownReport::new(
            false,
            vec![CleanupFailure::new(
                token.session_id.as_str(),
                TrailErrorCode::Timeout,
                "Session teardown exceeded its retirement deadline.",
            )],
        ),
    }
}
