//! The process-wide owner of Camera intent and its Runtime Session lease.
//!
//! Host producers and pending intent retain exactly one Session handle. Static images and
//! active Android Emulator scenes may detach. Releasing the runtime is the explicit terminal for a
//! producer lease: it keeps the provider's intent as detached state, while restarting reacquires
//! the lease when a producer is needed. Clear, cancellation and daemon shutdown all converge on
//! the same idempotent provider cleanup.

use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};

use async_trait::async_trait;
use tokio::sync::{oneshot, watch};
use trail_base::{DeviceId, DeviceNamespace, EventStream, OwnedTask, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_runtime::{DaemonDeviceStateBoard, DaemonRuntimeService};
use trail_daemon_services::OpenedSession;
use trail_device::{DeviceDiscoverySnapshot, DeviceObservedState, DiagnosticField, SafeDiagnostic};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{SessionCallConfirmation, SessionOwnerRequest};
use trail_session::DeviceSessionAccess;
use trail_tools::{
    CameraActivationConfirmationResult, CameraMutationOperation, CameraMutationResult, CameraRuntimeHealthResult,
    CameraRuntimeSnapshot, CameraRuntimeState, CameraSourceKind, CameraSourceSelection, CameraTransactionDisposition,
};

use crate::{DaemonFeature, DeviceTransition, ShutdownStage};

static LOG: Logger = Logger::new(Area::Daemon, "camera");

/// What the `camera` observation topic carries for one device: the payload of the Camera health
/// route, as the last lifecycle operation of the Camera controller left it. A health read reports
/// the producer's own verdict; a mutation, a confirmation or a cleanup reports its runtime,
/// healthy unless the runtime failed.
#[derive(Debug, Clone, PartialEq)]
pub struct DaemonCameraState {
    pub device_id: DeviceId,
    pub session_id: String,
    pub generation: u64,
    pub healthy: bool,
    pub runtime: CameraRuntimeSnapshot,
}

impl DaemonCameraState {
    fn health(result: &CameraRuntimeHealthResult) -> Self {
        Self {
            device_id: result.device_id.clone(),
            session_id: result.session_id.clone(),
            generation: result.generation,
            healthy: result.healthy,
            runtime: result.runtime.clone(),
        }
    }

    fn mutation(result: &CameraMutationResult) -> Self {
        Self {
            device_id: result.device_id.clone(),
            session_id: result.session_id.clone(),
            generation: result.generation,
            healthy: result.report.current.state != CameraRuntimeState::Failed,
            runtime: result.report.current.clone(),
        }
    }

    fn confirmation(result: &CameraActivationConfirmationResult) -> Self {
        Self {
            device_id: result.device_id.clone(),
            session_id: result.session_id.clone(),
            generation: result.generation,
            healthy: result.runtime.state != CameraRuntimeState::Failed,
            runtime: result.runtime.clone(),
        }
    }
}

/// What the controller asks of a device's Camera provider, through a lease it holds.
#[async_trait]
pub trait CameraBackend: Send + Sync {
    async fn set_source(
        &self,
        selection: &CameraSourceSelection,
        access: &DeviceSessionAccess,
    ) -> TrailResult<CameraMutationResult>;

    async fn clear(&self, access: &DeviceSessionAccess) -> TrailResult<CameraMutationResult>;

    /// The clear of a cleanup nobody asked for (shutdown, Session retiring): off, with the
    /// person's chosen source kept for the next daemon.
    async fn cleanup(&self, access: &DeviceSessionAccess) -> TrailResult<CameraMutationResult> {
        self.clear(access).await
    }

    async fn health(&self, access: &DeviceSessionAccess) -> TrailResult<CameraRuntimeHealthResult>;

    async fn restart_runtime(&self, access: &DeviceSessionAccess) -> TrailResult<CameraMutationResult>;

    async fn release_runtime(&self, access: &DeviceSessionAccess) -> TrailResult<CameraMutationResult>;

    async fn confirm_active(&self, access: &DeviceSessionAccess) -> TrailResult<CameraActivationConfirmationResult>;

    /// The provider's producer health events for a retained lease; `capability_unavailable`
    /// without them, and then the topic follows the lifecycle operations and each observer's
    /// first read only.
    async fn health_changes(
        &self,
        access: &DeviceSessionAccess,
    ) -> TrailResult<EventStream<CameraRuntimeHealthResult>> {
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The Camera backend does not signal producer health changes.",
        )
        .detail("deviceId", access.device_id().as_str()))
    }
}

/// The daemon's Runtime as the Camera backend.
pub(crate) struct RuntimeCameraBackend(pub(crate) Arc<DaemonRuntimeService>);

#[async_trait]
impl CameraBackend for RuntimeCameraBackend {
    async fn set_source(
        &self,
        selection: &CameraSourceSelection,
        access: &DeviceSessionAccess,
    ) -> TrailResult<CameraMutationResult> {
        self.0.set_camera_source_using(access, selection).await
    }

    async fn clear(&self, access: &DeviceSessionAccess) -> TrailResult<CameraMutationResult> {
        self.0.clear_camera_using(access).await
    }

    async fn cleanup(&self, access: &DeviceSessionAccess) -> TrailResult<CameraMutationResult> {
        self.0.clear_camera_keeping_selection_using(access).await
    }

    async fn health(&self, access: &DeviceSessionAccess) -> TrailResult<CameraRuntimeHealthResult> {
        self.0.camera_runtime_health_using(access).await
    }

    async fn restart_runtime(&self, access: &DeviceSessionAccess) -> TrailResult<CameraMutationResult> {
        self.0.restart_camera_runtime_using(access).await
    }

    async fn release_runtime(&self, access: &DeviceSessionAccess) -> TrailResult<CameraMutationResult> {
        self.0.release_camera_runtime_using(access).await
    }

    async fn confirm_active(&self, access: &DeviceSessionAccess) -> TrailResult<CameraActivationConfirmationResult> {
        self.0.confirm_camera_active_using(access).await
    }

    async fn health_changes(
        &self,
        access: &DeviceSessionAccess,
    ) -> TrailResult<EventStream<CameraRuntimeHealthResult>> {
        self.0.observe_camera_health_changes_using(access).await
    }
}

/// Which Session a Camera entry belongs to.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct CameraLeaseOwnership {
    pub device_id: DeviceId,
    pub daemon_boot_id: String,
    pub session_id: String,
    pub generation: u64,
}

impl CameraLeaseOwnership {
    fn of(opened: &OpenedSession) -> Self {
        Self {
            device_id: opened.snapshot.device_id.clone(),
            daemon_boot_id: opened.snapshot.daemon_boot_id.clone(),
            session_id: opened.snapshot.session_id.clone(),
            generation: opened.snapshot.generation,
        }
    }
}

#[derive(Clone)]
struct Retained {
    session: Arc<OpenedSession>,
    owner: SessionOwnerRequest,
    ownership: CameraLeaseOwnership,
}

#[derive(Clone)]
enum Stable {
    Retained(Retained),
    Detached { owner: SessionOwnerRequest, ownership: CameraLeaseOwnership },
}

impl Stable {
    fn ownership(&self) -> &CameraLeaseOwnership {
        match self {
            Self::Retained(intent) => &intent.ownership,
            Self::Detached { ownership, .. } => ownership,
        }
    }

    fn owner(&self) -> &SessionOwnerRequest {
        match self {
            Self::Retained(intent) => &intent.owner,
            Self::Detached { owner, .. } => owner,
        }
    }

    /// The lease this entry retains, if it retains one.
    fn retained_ownership(&self) -> Option<&CameraLeaseOwnership> {
        match self {
            Self::Retained(intent) => Some(&intent.ownership),
            Self::Detached { .. } => None,
        }
    }
}

#[derive(Clone)]
struct Transition {
    id: u64,
    previous: Option<Stable>,
    /// An observer's first read, or the release of a lease whose device stopped or rebooted: a
    /// lifecycle request waits for it instead of answering `claimConflict`.
    passive: bool,
}

#[derive(Clone)]
enum Entry {
    Transition(Transition),
    Stable(Stable),
}

#[derive(Clone, Copy)]
enum Completion {
    SourceDriven(Option<CameraSourceKind>),
    DetachWhenConfigured,
    Remove,
}

enum Mutation {
    SetSource(CameraSourceSelection),
    Clear,
    Restart,
    Release,
}

type CleanupOutcome = TrailResult<CameraMutationResult>;

struct Watch {
    ownership: CameraLeaseOwnership,
    _task: OwnedTask<()>,
}

#[derive(Default)]
struct State {
    entries: HashMap<DeviceId, Entry>,
    next_transition: u64,
    termination_requests: HashSet<DeviceId>,
    transition_release_requests: HashSet<DeviceId>,
    transition_waiters: HashMap<DeviceId, Vec<oneshot::Sender<Option<CleanupOutcome>>>>,
    all_transition_waiters: Vec<oneshot::Sender<()>>,
    closing: bool,
    /// Devices whose published state has a live producer: the ones a device that stops or
    /// restarts outside an operation leaves with a dead source.
    live: HashSet<DeviceId>,
    /// Each started device's boot identity as the device catalog last reported it.
    observed_boots: HashMap<DeviceId, String>,
    /// The producer health events of each retained lease: a producer that dies between
    /// operations reaches the topic without a read and without a timer.
    watches: HashMap<DeviceId, Watch>,
    /// Releases of the leases a device that stopped by itself left behind. A sender goes when its
    /// release ends.
    stop_releases: HashMap<u64, watch::Receiver<()>>,
    next_stop_release: u64,
    /// A producer health event that arrived while an operation held the lease it belongs to: the
    /// operation may publish a verdict older than the event, so the lease is read again once the
    /// operation ends.
    health_dirty: HashMap<DeviceId, CameraLeaseOwnership>,
}

impl State {
    fn has_transition(&self) -> bool {
        self.entries.values().any(|entry| matches!(entry, Entry::Transition(_)))
    }

    fn transition(&self, device_id: &DeviceId) -> Option<&Transition> {
        match self.entries.get(device_id) {
            Some(Entry::Transition(transition)) => Some(transition),
            _ => None,
        }
    }

    fn stable(&self, device_id: &DeviceId) -> Option<&Stable> {
        match self.entries.get(device_id) {
            Some(Entry::Stable(stable)) => Some(stable),
            _ => None,
        }
    }

    fn retained(&self, device_id: &DeviceId) -> Option<&Retained> {
        match self.stable(device_id) {
            Some(Stable::Retained(intent)) => Some(intent),
            _ => None,
        }
    }

    fn should_terminate(&self, device_id: &DeviceId, transition_id: u64) -> bool {
        match self.transition(device_id) {
            Some(current) if current.id == transition_id => {
                self.closing || self.termination_requests.contains(device_id)
            }
            _ => true,
        }
    }

    fn next_transition_id(&mut self) -> u64 {
        self.next_transition = self.next_transition.wrapping_add(1).max(1);
        self.next_transition
    }

    /// Registers for the end of the device's transition.
    fn wait_for(&mut self, device_id: &DeviceId) -> oneshot::Receiver<Option<CleanupOutcome>> {
        let (sender, receiver) = oneshot::channel();
        self.transition_waiters.entry(device_id.clone()).or_default().push(sender);
        receiver
    }

    fn begin_transition(
        &mut self,
        device_id: &DeviceId,
        expected: Option<&CameraLeaseOwnership>,
        passive: bool,
    ) -> TrailResult<Transition> {
        if self.closing {
            return Err(unavailable());
        }
        let previous = match self.entries.get(device_id) {
            Some(Entry::Stable(stable)) => Some(stable.clone()),
            Some(Entry::Transition(_)) => {
                return Err(TrailError::new(
                    TrailErrorCode::ClaimConflict,
                    "Another Camera lifecycle mutation already owns this device.",
                )
                .detail("deviceId", device_id.as_str()));
            }
            None => None,
        };
        require_ownership(expected, previous.as_ref().map(Stable::ownership), device_id)?;
        let transition = Transition { id: self.next_transition_id(), previous, passive };
        self.entries.insert(device_id.clone(), Entry::Transition(transition.clone()));
        Ok(transition)
    }
}

/// Process-scoped owner of Camera intent. Every Camera state it leaves a device in is published to
/// its board, the source of the `camera` observation topic, which never reads the device on a
/// timer (a read takes the lifecycle slot, so a poll would turn the person's own changes into
/// conflicts).
pub struct DaemonCameraController {
    me: Weak<Self>,
    runtime: Arc<DaemonRuntimeService>,
    backend: Arc<dyn CameraBackend>,
    states: DaemonDeviceStateBoard<DaemonCameraState>,
    state: Mutex<State>,
    /// Held while the shutdown runs, `true` once it finished.
    shutdown_done: tokio::sync::Mutex<bool>,
}

impl DaemonCameraController {
    pub fn new(runtime: Arc<DaemonRuntimeService>, backend: Arc<dyn CameraBackend>) -> Arc<Self> {
        Arc::new_cyclic(|me| Self {
            me: me.clone(),
            runtime,
            backend,
            states: DaemonDeviceStateBoard::new(),
            state: Mutex::default(),
            shutdown_done: tokio::sync::Mutex::new(false),
        })
    }

    pub fn states(&self) -> &DaemonDeviceStateBoard<DaemonCameraState> {
        &self.states
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn me(&self) -> TrailResult<Arc<Self>> {
        self.me.upgrade().ok_or_else(unavailable)
    }

    pub async fn set_source(
        &self,
        device_id: &DeviceId,
        selection: CameraSourceSelection,
        owner: SessionOwnerRequest,
        expected: Option<&CameraLeaseOwnership>,
    ) -> TrailResult<CameraMutationResult> {
        let completion = Completion::SourceDriven(Some(selection.source.kind));
        self.mutate(device_id, owner, expected, completion, Mutation::SetSource(selection)).await
    }

    pub async fn restart_runtime(
        &self,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
        expected: Option<&CameraLeaseOwnership>,
    ) -> TrailResult<CameraMutationResult> {
        self.mutate(device_id, owner, expected, Completion::SourceDriven(None), Mutation::Restart).await
    }

    /// Stops the producer and releases its Session, keeping the provider's intent.
    pub async fn release_runtime(
        &self,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
        expected: Option<&CameraLeaseOwnership>,
    ) -> TrailResult<CameraMutationResult> {
        self.mutate(device_id, owner, expected, Completion::DetachWhenConfigured, Mutation::Release).await
    }

    /// Removes Camera intent and closes its Session lease.
    pub async fn clear(
        &self,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
        expected: Option<&CameraLeaseOwnership>,
    ) -> TrailResult<CameraMutationResult> {
        loop {
            let (waiting, passive) = {
                let mut state = self.lock();
                let Some(transition) = state.transition(device_id) else { break };
                let passive = transition.passive;
                if !passive {
                    let current = transition.previous.as_ref().map(Stable::ownership).cloned();
                    require_ownership(expected, current.as_ref(), device_id)?;
                    state.termination_requests.insert(device_id.clone());
                }
                (state.wait_for(device_id), passive)
            };
            let outcome = waiting.await.ok().flatten();
            if !passive {
                if let Some(outcome) = outcome {
                    return outcome;
                }
                break;
            }
        }
        self.mutate(device_id, owner, expected, Completion::Remove, Mutation::Clear).await
    }

    /// Cancels a pending mutation or clears a live intent, without creating work when already
    /// off.
    pub async fn cancel(&self, device_id: &DeviceId, expected: Option<&CameraLeaseOwnership>) -> TrailResult<()> {
        loop {
            let (waiting, passive, owner) = {
                let mut state = self.lock();
                match state.entries.get(device_id) {
                    Some(Entry::Transition(transition)) => {
                        let passive = transition.passive;
                        if !passive {
                            let current = transition.previous.as_ref().map(Stable::ownership).cloned();
                            require_ownership(expected, current.as_ref(), device_id)?;
                            state.termination_requests.insert(device_id.clone());
                        }
                        (Some(state.wait_for(device_id)), passive, None)
                    }
                    Some(Entry::Stable(stable)) => (None, false, Some(stable.owner().clone())),
                    None => return Ok(()),
                }
            };
            match (waiting, owner) {
                (Some(waiting), _) => {
                    let outcome = waiting.await.ok().flatten();
                    if !passive {
                        return outcome.map_or(Ok(()), |outcome| outcome.map(drop));
                    }
                }
                (None, Some(owner)) => return self.clear(device_id, owner, expected).await.map(drop),
                (None, None) => return Ok(()),
            }
        }
    }

    pub async fn runtime_health(
        &self,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
        expected: Option<&CameraLeaseOwnership>,
    ) -> TrailResult<CameraRuntimeHealthResult> {
        let transition = self.begin_after_passive_reads(device_id, expected).await?;
        let result = self.read_health(device_id, owner, transition, false).await?;
        self.publish(&mut self.lock(), DaemonCameraState::health(&result));
        Ok(result)
    }

    /// The Camera state of `device_id` for an observer that just subscribed, read now: a state
    /// published earlier may be stale (a producer that died between operations). The read never
    /// conflicts with the person: it waits for a running operation (which publishes when it
    /// ends), and an operation that arrives during it waits.
    pub async fn observed_state(
        &self,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
    ) -> TrailResult<DaemonCameraState> {
        let transition = loop {
            let waiting = {
                let mut state = self.lock();
                match state.transition(device_id) {
                    Some(_) => state.wait_for(device_id),
                    None => break state.begin_transition(device_id, None, true)?,
                }
            };
            // The outcome of the operation is its caller's; the read comes after it.
            let _ended = waiting.await;
        };
        let result = self.read_health(device_id, owner, transition, true).await?;
        let state = DaemonCameraState::health(&result);
        self.publish(&mut self.lock(), state.clone());
        Ok(state)
    }

    pub async fn confirm_active(
        &self,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
        expected: Option<&CameraLeaseOwnership>,
    ) -> TrailResult<CameraActivationConfirmationResult> {
        let transition = self.begin_after_passive_reads(device_id, expected).await?;
        let (me, device) = (self.me()?, device_id.clone());
        let confirmation = detached(async move {
            let backend = me.backend.clone();
            me.observe(
                &device,
                owner,
                transition,
                |access| async move { backend.confirm_active(&access).await },
                |result, access| {
                    require_same_session(
                        (&result.device_id, &result.session_id, result.generation),
                        access,
                        "The Camera confirmation belongs to a stale Session generation.",
                    )
                },
                |result| {
                    result.confirmed
                        && result.runtime.state == CameraRuntimeState::Active
                        && !requires_retained_lease(&result.device_id, &result.runtime, None)
                },
                |_| false,
            )
            .await
        })
        .await?;
        self.publish(&mut self.lock(), DaemonCameraState::confirmation(&confirmation));
        Ok(confirmation)
    }

    /// Lets an observer's first read (a passive transition) finish before a lifecycle request
    /// takes the slot, so the observer never makes the person's own change a `claimConflict`. A
    /// request abandoned while it waited never applies.
    async fn begin_after_passive_reads(
        &self,
        device_id: &DeviceId,
        expected: Option<&CameraLeaseOwnership>,
    ) -> TrailResult<Transition> {
        loop {
            let waiting = {
                let mut state = self.lock();
                match state.transition(device_id) {
                    Some(transition) if transition.passive => state.wait_for(device_id),
                    _ => return state.begin_transition(device_id, expected, false),
                }
            };
            let _ended = waiting.await;
        }
    }

    async fn read_health(
        &self,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
        transition: Transition,
        adopts_restored_source: bool,
    ) -> TrailResult<CameraRuntimeHealthResult> {
        let (me, device) = (self.me()?, device_id.clone());
        detached(async move {
            let backend = me.backend.clone();
            me.observe(
                &device,
                owner,
                transition,
                |access| async move { backend.health(&access).await },
                |result, access| {
                    require_same_session(
                        (&result.device_id, &result.session_id, result.generation),
                        access,
                        "The Camera health result belongs to a stale Session generation.",
                    )
                },
                |_| false,
                move |result| {
                    adopts_restored_source && requires_retained_lease(&result.device_id, &result.runtime, None)
                },
            )
            .await
        })
        .await
    }

    async fn mutate(
        &self,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
        expected: Option<&CameraLeaseOwnership>,
        completion: Completion,
        mutation: Mutation,
    ) -> TrailResult<CameraMutationResult> {
        let transition = self.begin_after_passive_reads(device_id, expected).await?;
        let (me, device) = (self.me()?, device_id.clone());
        detached(async move { me.run_mutation(&device, owner, transition, completion, mutation).await }).await
    }

    async fn lease(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        transition: &Transition,
    ) -> TrailResult<(Arc<OpenedSession>, bool)> {
        if let Some(Stable::Retained(intent)) = &transition.previous {
            return Ok((intent.session.clone(), true));
        }
        match self.runtime.open_session(device_id, owner).await {
            Ok(opened) => Ok((Arc::new(opened), false)),
            Err(error) => {
                self.finish_transition(device_id, transition.id, transition.previous.clone(), None);
                Err(error)
            }
        }
    }

    /// Ends a transition somebody asked to terminate: the source goes and its Session with it.
    async fn terminate(&self, device_id: &DeviceId, transition_id: u64, session: &OpenedSession) -> TrailError {
        let outcome = self.run_termination(session.handle.access(), device_id).await;
        session.handle.close();
        self.finish_transition(device_id, transition_id, None, Some(outcome));
        cancelled(device_id)
    }

    async fn run_mutation(
        &self,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
        transition: Transition,
        completion: Completion,
        mutation: Mutation,
    ) -> TrailResult<CameraMutationResult> {
        let (session, reused) = self.lease(device_id, &owner, &transition).await?;
        if self.lock().should_terminate(device_id, transition.id) {
            return Err(self.terminate(device_id, transition.id, &session).await);
        }
        let access = session.handle.access();
        let result = match &mutation {
            Mutation::SetSource(selection) => self.backend.set_source(selection, access).await,
            Mutation::Clear => self.backend.clear(access).await,
            Mutation::Restart => self.backend.restart_runtime(access).await,
            Mutation::Release => self.backend.release_runtime(access).await,
        }
        .and_then(|result| {
            require_mutation_session(&result, access)?;
            require_completion(&result, completion)?;
            Ok(result)
        });
        let result = match result {
            Ok(result) => result,
            Err(error) => {
                if self.lock().should_terminate(device_id, transition.id) {
                    return Err(self.terminate(device_id, transition.id, &session).await);
                }
                if !reused {
                    session.handle.close();
                }
                self.finish_transition(device_id, transition.id, transition.previous.clone(), None);
                return Err(error);
            }
        };

        if self.lock().should_terminate(device_id, transition.id) {
            if matches!(completion, Completion::Remove) {
                session.handle.close();
                self.finish_transition(device_id, transition.id, None, Some(Ok(result.clone())));
                self.publish(&mut self.lock(), DaemonCameraState::mutation(&result));
                return Ok(result);
            }
            return Err(self.terminate(device_id, transition.id, &session).await);
        }

        let ownership = CameraLeaseOwnership::of(&session);
        let current = &result.report.current;
        let retains =
            matches!(completion, Completion::SourceDriven(kind) if requires_retained_lease(device_id, current, kind));
        if retains {
            let intent = Stable::Retained(Retained { session: session.clone(), owner, ownership });
            self.finish_transition(device_id, transition.id, Some(intent), None);
        } else if !matches!(completion, Completion::Remove) && current.state != CameraRuntimeState::Off {
            session.handle.close();
            if self.lock().should_terminate(device_id, transition.id) {
                let outcome = self.clean_detached_intent(device_id, &owner, &ownership).await;
                self.finish_transition(device_id, transition.id, None, Some(outcome));
                return Err(cancelled(device_id));
            }
            let detached = Stable::Detached { owner, ownership };
            self.finish_transition(device_id, transition.id, Some(detached), None);
        } else {
            session.handle.close();
            self.finish_transition(device_id, transition.id, None, None);
        }
        self.publish(&mut self.lock(), DaemonCameraState::mutation(&result));
        Ok(result)
    }

    #[allow(clippy::too_many_arguments)]
    async fn observe<V, Operation, Running>(
        &self,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
        transition: Transition,
        operation: Operation,
        validate: impl Fn(&V, &DeviceSessionAccess) -> TrailResult<()> + Send,
        detach_when: impl Fn(&V) -> bool + Send,
        adopt_when: impl Fn(&V) -> bool + Send,
    ) -> TrailResult<V>
    where
        V: Send,
        Operation: FnOnce(DeviceSessionAccess) -> Running + Send,
        Running: Future<Output = TrailResult<V>> + Send,
    {
        let (session, reused) = self.lease(device_id, &owner, &transition).await?;
        let access = session.handle.access().clone();
        let value = operation(access.clone()).await.and_then(|value| {
            validate(&value, &access)?;
            Ok(value)
        });
        let value = match value {
            Ok(value) => value,
            Err(error) => {
                if self.lock().should_terminate(device_id, transition.id) {
                    return Err(self.terminate(device_id, transition.id, &session).await);
                }
                if !reused {
                    session.handle.close();
                }
                self.finish_transition(device_id, transition.id, transition.previous.clone(), None);
                return Err(error);
            }
        };

        if self.lock().should_terminate(device_id, transition.id) {
            return Err(self.terminate(device_id, transition.id, &session).await);
        }
        if !reused && transition.previous.is_none() && adopt_when(&value) {
            // A read found a source this controller holds no lease for (the provider restored it
            // after a daemon restart): the Session that just read it becomes the lease, so the
            // producer is held, watched and released like one the person started here.
            let ownership = CameraLeaseOwnership::of(&session);
            let intent = Stable::Retained(Retained { session, owner, ownership });
            self.finish_transition(device_id, transition.id, Some(intent), None);
            return Ok(value);
        }
        match &transition.previous {
            Some(Stable::Retained(intent)) if reused && detach_when(&value) => {
                session.handle.close();
                let detached = Stable::Detached { owner: intent.owner.clone(), ownership: intent.ownership.clone() };
                self.finish_transition(device_id, transition.id, Some(detached), None);
            }
            previous => {
                if !reused {
                    session.handle.close();
                }
                self.finish_transition(device_id, transition.id, previous.clone(), None);
            }
        }
        Ok(value)
    }

    fn finish_transition(
        &self,
        device_id: &DeviceId,
        transition_id: u64,
        stable: Option<Stable>,
        outcome: Option<CleanupOutcome>,
    ) {
        let mut state = self.lock();
        if state.transition(device_id).is_none_or(|current| current.id != transition_id) {
            return;
        }
        match stable {
            Some(stable) => state.entries.insert(device_id.clone(), Entry::Stable(stable)),
            None => state.entries.remove(device_id),
        };
        self.reconcile_watch(&mut state, device_id);
        if let Some(dirty) = state.health_dirty.remove(device_id)
            && state.retained(device_id).is_some_and(|intent| intent.ownership == dirty)
        {
            self.schedule_health_reread(device_id, dirty);
        }
        state.termination_requests.remove(device_id);
        state.transition_release_requests.remove(device_id);
        for waiter in state.transition_waiters.remove(device_id).unwrap_or_default() {
            // A waiter that gave up no longer needs the outcome.
            let _gone = waiter.send(outcome.clone());
        }
        if !state.has_transition() {
            for waiter in state.all_transition_waiters.drain(..) {
                let _gone = waiter.send(());
            }
        }
    }

    /// Removes all retained or detached Camera state for one device before a lifecycle stop.
    pub async fn prepare_for_device_transition(&self, device_id: &DeviceId) -> TrailResult<()> {
        let waiting = {
            let mut state = self.lock();
            state.transition(device_id).is_some().then(|| {
                state.transition_release_requests.insert(device_id.clone());
                state.termination_requests.insert(device_id.clone());
                state.wait_for(device_id)
            })
        };
        if let Some(waiting) = waiting
            && let Some(Err(error)) = waiting.await.ok().flatten()
        {
            return Err(error);
        }

        let intent = {
            let mut state = self.lock();
            let Some(stable) = state.stable(device_id).cloned() else { return Ok(()) };
            match stable {
                Stable::Retained(intent) => intent,
                Stable::Detached { ownership, .. } => {
                    // A detached source owns no producer or Session: stopping the device is
                    // its terminal, and no Session may be opened after the Runtime fence.
                    state.entries.remove(device_id);
                    self.reconcile_watch(&mut state, device_id);
                    let off = DaemonCameraState {
                        device_id: device_id.clone(),
                        session_id: ownership.session_id,
                        generation: ownership.generation,
                        healthy: true,
                        runtime: CameraRuntimeSnapshot::new(CameraRuntimeState::Off),
                    };
                    self.publish(&mut state, off);
                    return Ok(());
                }
            }
        };
        let outcome = self.run_transition_release(intent.session.handle.access(), device_id).await;
        match outcome {
            Ok(_) => {
                intent.session.handle.close();
                let mut state = self.lock();
                state.entries.remove(device_id);
                self.reconcile_watch(&mut state, device_id);
                Ok(())
            }
            Err(error) => {
                let mut state = self.lock();
                state.entries.insert(device_id.clone(), Entry::Stable(Stable::Retained(intent)));
                self.reconcile_watch(&mut state, device_id);
                Err(error)
            }
        }
    }

    /// Stops admission and drains every retained or detached Camera intent exactly once.
    pub async fn shutdown(&self) {
        let mut done = self.shutdown_done.lock().await;
        if *done {
            return;
        }
        {
            let mut state = self.lock();
            state.closing = true;
            let running: Vec<DeviceId> = state
                .entries
                .iter()
                .filter(|(_, entry)| matches!(entry, Entry::Transition(_)))
                .map(|(device_id, _)| device_id.clone())
                .collect();
            state.termination_requests.extend(running);
        }
        let Ok(me) = self.me() else { return };
        // The drain runs to its end even when the caller's deadline gives up on it.
        let drain = tokio::spawn(async move { me.drain().await });
        if let Err(error) = drain.await {
            LOG.debug("Camera shutdown did not finish", &[("error", LogValue::error(&error))]);
        }
        *done = true;
    }

    async fn drain(&self) {
        let waiting = {
            let mut state = self.lock();
            state.has_transition().then(|| {
                let (sender, receiver) = oneshot::channel();
                state.all_transition_waiters.push(sender);
                receiver
            })
        };
        if let Some(waiting) = waiting {
            let _ended = waiting.await;
        }
        self.wait_for_device_stop_releases().await;
        let mut devices: Vec<DeviceId> = self.lock().entries.keys().cloned().collect();
        devices.sort_by(|left, right| left.as_str().cmp(right.as_str()));
        for device_id in devices {
            let stable = self.lock().stable(&device_id).cloned();
            if let Some(stable) = stable {
                self.terminate_during_shutdown(&device_id, stable).await;
            }
        }
        let watches = std::mem::take(&mut self.lock().watches);
        drop(watches);
    }

    async fn terminate_during_shutdown(&self, device_id: &DeviceId, stable: Stable) {
        let session = match &stable {
            Stable::Retained(intent) => intent.session.clone(),
            Stable::Detached { owner, ownership } => match self.runtime.open_session(device_id, owner).await {
                Ok(opened) => Arc::new(opened),
                Err(error) => {
                    log_cleanup_failure(&error, device_id, "open cleanup Session");
                    let mut state = self.lock();
                    state.entries.remove(device_id);
                    self.reconcile_watch(&mut state, device_id);
                    self.publish_cleanup_unknown(
                        &mut state,
                        device_id,
                        &ownership.session_id,
                        ownership.generation,
                        &error,
                        "shutdown",
                    );
                    return;
                }
            },
        };
        if let Err(error) = self.run_cleanup(session.handle.access(), device_id).await {
            log_cleanup_failure(&error, device_id, "shutdown");
        }
        session.handle.close();
        let mut state = self.lock();
        state.entries.remove(device_id);
        self.reconcile_watch(&mut state, device_id);
    }

    async fn run_cleanup(&self, access: &DeviceSessionAccess, device_id: &DeviceId) -> CleanupOutcome {
        let outcome = self.backend.cleanup(access).await.and_then(|result| {
            require_mutation_session(&result, access)?;
            require_completion(&result, Completion::Remove)?;
            Ok(result)
        });
        let mut state = self.lock();
        match &outcome {
            Ok(result) => self.publish(&mut state, DaemonCameraState::mutation(result)),
            Err(error) => {
                log_cleanup_failure(error, device_id, "cleanup");
                // Every caller drops the device's entry after a cleanup: the source it leaves is
                // unknown, so the topic must not keep showing the one before.
                self.publish_cleanup_unknown(
                    &mut state,
                    device_id,
                    access.session_id(),
                    access.generation(),
                    error,
                    "cleanup",
                );
            }
        }
        outcome
    }

    async fn run_termination(&self, access: &DeviceSessionAccess, device_id: &DeviceId) -> CleanupOutcome {
        let releasing = {
            let state = self.lock();
            state.transition_release_requests.contains(device_id) && !state.closing
        };
        if !releasing {
            return self.run_cleanup(access, device_id).await;
        }
        // A termination drops the entry whatever the release did: a failed release leaves an
        // unknown source.
        let outcome = self.run_transition_release(access, device_id).await;
        if let Err(error) = &outcome {
            self.publish_cleanup_unknown(
                &mut self.lock(),
                device_id,
                access.session_id(),
                access.generation(),
                error,
                "device transition release",
            );
        }
        outcome
    }

    /// A device restart is the application boundary for a cold-boot Camera configuration: the
    /// live producer is released and the source intent the next boot consumes is kept; clearing
    /// here would erase the requested source.
    async fn run_transition_release(&self, access: &DeviceSessionAccess, device_id: &DeviceId) -> CleanupOutcome {
        let outcome = self.backend.release_runtime(access).await.and_then(|result| {
            require_mutation_session(&result, access)?;
            require_completion(&result, Completion::DetachWhenConfigured)?;
            Ok(result)
        });
        match &outcome {
            Ok(result) => self.publish(&mut self.lock(), DaemonCameraState::mutation(result)),
            Err(error) => log_cleanup_failure(error, device_id, "device transition release"),
        }
        outcome
    }

    async fn clean_detached_intent(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        ownership: &CameraLeaseOwnership,
    ) -> CleanupOutcome {
        match self.runtime.open_session(device_id, owner).await {
            Ok(opened) => {
                let outcome = self.run_cleanup(opened.handle.access(), device_id).await;
                opened.handle.close();
                outcome
            }
            Err(error) => {
                log_cleanup_failure(&error, device_id, "late cancellation");
                self.publish_cleanup_unknown(
                    &mut self.lock(),
                    device_id,
                    &ownership.session_id,
                    ownership.generation,
                    &error,
                    "late cancellation",
                );
                Err(error)
            }
        }
    }

    /// Records `camera` as the device's Camera state on the `camera` topic.
    fn publish(&self, state: &mut State, camera: DaemonCameraState) {
        if camera.runtime.state == CameraRuntimeState::Active {
            state.live.insert(camera.device_id.clone());
        } else {
            state.live.remove(&camera.device_id);
        }
        let device_id = camera.device_id.clone();
        self.states.publish(camera, &device_id);
    }

    /// A cleanup that failed and dropped the device's entry: the source the device keeps is not
    /// known, so the topic says so (failed, unhealthy).
    fn publish_cleanup_unknown(
        &self,
        state: &mut State,
        device_id: &DeviceId,
        session_id: &str,
        generation: u64,
        error: &TrailError,
        context: &str,
    ) {
        let previous = self.states.latest(device_id).map(|latest| latest.runtime);
        let diagnostic = SafeDiagnostic::new(
            Self::CLEANUP_UNKNOWN_CODE,
            "Camera cleanup failed; the source the device keeps is unknown.",
            vec![DiagnosticField::new("context", context), DiagnosticField::new("errorCode", error.code.as_str())],
        );
        let camera = DaemonCameraState {
            device_id: device_id.clone(),
            session_id: session_id.to_owned(),
            generation,
            healthy: false,
            runtime: failed_runtime(previous, diagnostic),
        };
        self.publish(state, camera);
    }

    pub const CLEANUP_UNKNOWN_CODE: &'static str = "camera_cleanup_failed";
    pub const DEVICE_STOPPED_CODE: &'static str = "camera_device_stopped";
    pub const DEVICE_RESTARTED_CODE: &'static str = "camera_device_restarted";

    /// The device catalog changed: a device that stopped or booted again outside a Camera
    /// operation took its live producer with it, and no operation will say so. Its state becomes
    /// failed and unhealthy; the next operation or health read publishes the truth again. Such a
    /// device also ended the Session its lease holds, so the lease goes. A device in a Camera
    /// operation is left to that operation, and one the catalog does not list (a discovery that
    /// failed) is left as it is.
    pub fn devices_observed(&self, snapshot: &DeviceDiscoverySnapshot) {
        let mut boots = HashMap::new();
        let mut power = HashMap::new();
        for device in &snapshot.devices {
            power.insert(device.device_id.clone(), device.observed_state);
            if device.observed_state == DeviceObservedState::Started
                && let Some(boot) = &device.boot_identity
            {
                boots.insert(device.device_id.clone(), boot.clone());
            }
        }
        let mut state = self.lock();
        let previous_boots = std::mem::replace(&mut state.observed_boots, boots);
        let mut devices: HashSet<DeviceId> = state.live.clone();
        devices.extend(
            state
                .entries
                .iter()
                .filter(|(_, entry)| matches!(entry, Entry::Stable(_)))
                .map(|(device_id, _)| device_id.clone()),
        );
        let mut devices: Vec<DeviceId> = devices.into_iter().collect();
        devices.sort_by(|left, right| left.as_str().cmp(right.as_str()));
        for device_id in devices {
            if state.transition(&device_id).is_some() {
                continue;
            }
            let code = match power.get(&device_id) {
                Some(DeviceObservedState::Stopped) => Self::DEVICE_STOPPED_CODE,
                Some(DeviceObservedState::Started) => {
                    let rebooted = previous_boots
                        .get(&device_id)
                        .zip(state.observed_boots.get(&device_id))
                        .is_some_and(|(before, now)| before != now);
                    if !rebooted || !(state.live.contains(&device_id) || state.retained(&device_id).is_some()) {
                        continue;
                    }
                    Self::DEVICE_RESTARTED_CODE
                }
                _ => continue,
            };
            if let Some(latest) = self.states.latest(&device_id)
                && latest.runtime.state != CameraRuntimeState::Off
            {
                LOG.debug(
                    "Camera producer gone with its device",
                    &[("device_id", LogValue::id(&device_id)), ("reason", LogValue::private(code))],
                );
                let diagnostic = SafeDiagnostic::new(
                    code,
                    "The device stopped or restarted; the Camera source no longer runs.",
                    Vec::new(),
                );
                let gone = DaemonCameraState {
                    device_id: device_id.clone(),
                    session_id: latest.session_id,
                    generation: latest.generation,
                    healthy: false,
                    runtime: failed_runtime(Some(latest.runtime), diagnostic),
                };
                self.publish(&mut state, gone);
            }
            // A reboot ends the Session of a retained lease as a stop does. A detached source
            // owns no Session and keeps its intent over a reboot.
            if code == Self::DEVICE_STOPPED_CODE || state.retained(&device_id).is_some() {
                self.release_lease_of_ended_session(&mut state, &device_id, code);
            }
        }
    }

    /// The entry goes (a stop is the Camera terminal) and a retained lease is released. The
    /// provider is asked, best effort, to stop its host-side producer through that lease first,
    /// since its Session may already be gone. Until that release ends the device holds a passive
    /// transition: an operation that arrives meanwhile waits for it instead of starting a producer
    /// the late release would stop.
    fn release_lease_of_ended_session(&self, state: &mut State, device_id: &DeviceId, reason: &'static str) {
        let Some(stable) = state.stable(device_id).cloned() else { return };
        let Stable::Retained(intent) = stable else {
            state.entries.remove(device_id);
            self.reconcile_watch(state, device_id);
            return;
        };
        let Ok(me) = self.me() else { return };
        let transition_id = state.next_transition_id();
        let transition = Transition { id: transition_id, previous: None, passive: true };
        state.entries.insert(device_id.clone(), Entry::Transition(transition));
        // The lease's producer events end with it; a transition alone keeps the watch.
        state.watches.remove(device_id);
        state.health_dirty.remove(device_id);
        state.next_stop_release += 1;
        let release_id = state.next_stop_release;
        let (ended, waiting) = watch::channel(());
        state.stop_releases.insert(release_id, waiting);
        let device_id = device_id.clone();
        tokio::spawn(async move {
            if let Err(error) = me.backend.release_runtime(intent.session.handle.access()).await {
                LOG.debug(
                    "Camera producer release after the device stopped or rebooted failed",
                    &[
                        ("device_id", LogValue::id(&device_id)),
                        ("reason", LogValue::private(reason)),
                        ("error", LogValue::error(&error)),
                    ],
                );
            }
            intent.session.handle.close();
            me.lock().stop_releases.remove(&release_id);
            me.finish_transition(&device_id, transition_id, None, None);
            drop(ended);
        });
    }

    /// Waits for the lease releases of devices that stopped by themselves.
    #[doc(hidden)]
    pub async fn wait_for_device_stop_releases(&self) {
        loop {
            let Some(mut release) = self.lock().stop_releases.values().next().cloned() else { return };
            // Ends with an error when the release drops its sender.
            while release.changed().await.is_ok() {}
        }
    }

    /// One producer health watch per retained lease: started when a lease is retained, kept while
    /// the same lease stays (across the operations that reuse it), cancelled when the entry
    /// detaches or goes. A transition keeps the watch; the operation publishes on its own.
    fn reconcile_watch(&self, state: &mut State, device_id: &DeviceId) {
        match state.entries.get(device_id) {
            Some(Entry::Transition(_)) => {}
            Some(Entry::Stable(Stable::Retained(intent))) => {
                if state.watches.get(device_id).is_some_and(|watch| watch.ownership == intent.ownership) {
                    return;
                }
                let watch = self.start_watch(device_id, intent);
                state.watches.insert(device_id.clone(), watch);
            }
            Some(Entry::Stable(Stable::Detached { .. })) | None => {
                state.watches.remove(device_id);
            }
        }
    }

    fn start_watch(&self, device_id: &DeviceId, intent: &Retained) -> Watch {
        let access = intent.session.handle.access().clone();
        let ownership = intent.ownership.clone();
        let (backend, me) = (self.backend.clone(), self.me.clone());
        let (device_id, lease) = (device_id.clone(), ownership.clone());
        let task = OwnedTask::spawn(async move {
            let mut changes = match backend.health_changes(&access).await {
                Ok(changes) => changes,
                Err(error) => {
                    // A provider without producer events leaves the topic to its operations and
                    // to each observer's first read.
                    LOG.debug(
                        "Camera producer health events unavailable",
                        &[("device_id", LogValue::id(&device_id)), ("error", LogValue::error(&error))],
                    );
                    return;
                }
            };
            while let Some(result) = changes.next().await {
                let Some(controller) = me.upgrade() else { return };
                controller.producer_health_changed(&result, &device_id, &lease);
            }
        });
        Watch { ownership, _task: task }
    }

    /// A producer changed on its own: the topic carries the provider's verdict as a health read
    /// would, without taking the lifecycle slot. A change for a lease that moved on is dropped.
    /// One that arrives while an operation holds the same lease is deferred: the operation may
    /// publish a verdict read before the change.
    fn producer_health_changed(
        &self,
        result: &CameraRuntimeHealthResult,
        device_id: &DeviceId,
        ownership: &CameraLeaseOwnership,
    ) {
        let matches_lease = result.device_id == *device_id
            && result.session_id == ownership.session_id
            && result.generation == ownership.generation;
        let mut state = self.lock();
        let held = state.retained(device_id).is_some_and(|intent| intent.ownership == *ownership);
        let in_operation = state
            .transition(device_id)
            .and_then(|transition| transition.previous.as_ref())
            .and_then(Stable::retained_ownership)
            == Some(ownership);
        if matches_lease && held {
            LOG.debug(
                "Camera producer health changed",
                &[("device_id", LogValue::id(device_id)), ("healthy", LogValue::public(result.healthy))],
            );
            self.publish(&mut state, DaemonCameraState::health(result));
        } else if matches_lease && in_operation {
            LOG.debug(
                "Camera producer health change deferred",
                &[("device_id", LogValue::id(device_id)), ("healthy", LogValue::public(result.healthy))],
            );
            state.health_dirty.insert(device_id.clone(), ownership.clone());
        } else {
            LOG.debug("Camera producer health change dropped", &[("device_id", LogValue::id(device_id))]);
        }
    }

    /// Reads the health of a lease whose producer changed during an operation, after it ended. The
    /// read is an observer's (passive): it never conflicts with the person.
    fn schedule_health_reread(&self, device_id: &DeviceId, ownership: CameraLeaseOwnership) {
        let Ok(me) = self.me() else { return };
        let device_id = device_id.clone();
        tokio::spawn(async move { me.reread_health(&device_id, ownership).await });
    }

    async fn reread_health(&self, device_id: &DeviceId, ownership: CameraLeaseOwnership) {
        let (owner, transition) = {
            let mut state = self.lock();
            if let Some(intent) = state.retained(device_id)
                && intent.ownership == ownership
            {
                let owner = intent.owner.clone();
                match state.begin_transition(device_id, Some(&ownership), true) {
                    Ok(transition) => (owner, transition),
                    Err(error) => {
                        log_reread_failure(&error, device_id);
                        return;
                    }
                }
            } else if state
                .transition(device_id)
                .and_then(|transition| transition.previous.as_ref())
                .and_then(Stable::retained_ownership)
                == Some(&ownership)
            {
                // Another operation took the lease first: its end reads again.
                state.health_dirty.insert(device_id.clone(), ownership);
                return;
            } else {
                LOG.debug("Camera producer health reread skipped", &[("device_id", LogValue::id(device_id))]);
                return;
            }
        };
        match self.read_health(device_id, owner, transition, false).await {
            Ok(result) => self.publish(&mut self.lock(), DaemonCameraState::health(&result)),
            Err(error) => log_reread_failure(&error, device_id),
        }
    }

    #[doc(hidden)]
    pub fn ownership(&self, device_id: &DeviceId) -> Option<CameraLeaseOwnership> {
        self.lock().stable(device_id).map(|stable| stable.ownership().clone())
    }

    #[doc(hidden)]
    pub fn has_retained_lease(&self, device_id: &DeviceId) -> bool {
        self.lock().retained(device_id).is_some()
    }

    #[doc(hidden)]
    pub fn is_termination_pending(&self, device_id: &DeviceId) -> bool {
        self.lock().termination_requests.contains(device_id)
    }

    /// Whether a producer health event waits for the operation holding its lease to end.
    #[doc(hidden)]
    pub fn is_producer_health_dirty(&self, device_id: &DeviceId) -> bool {
        self.lock().health_dirty.contains_key(device_id)
    }
}

/// Runs a Camera operation on a task of its own: a caller that gives up never leaves the device's
/// lifecycle slot taken. The person's confirmation of the call goes with it.
async fn detached<T: Send + 'static>(work: impl Future<Output = TrailResult<T>> + Send + 'static) -> TrailResult<T> {
    let confirmed = SessionCallConfirmation::is_confirmed();
    tokio::spawn(SessionCallConfirmation::scope(confirmed, work))
        .await
        .map_err(|_| TrailError::new(TrailErrorCode::Internal, "The daemon could not finish the Camera operation."))?
}

fn failed_runtime(previous: Option<CameraRuntimeSnapshot>, diagnostic: SafeDiagnostic) -> CameraRuntimeSnapshot {
    let mut runtime = CameraRuntimeSnapshot::new(CameraRuntimeState::Failed);
    if let Some(previous) = previous {
        runtime.active_source = previous.active_source;
        runtime.pending_source = previous.pending_source;
        runtime.application_id = previous.application_id;
    }
    runtime.diagnostic = Some(diagnostic);
    runtime
}

/// The Android Emulator owns its active scene, including video playback and webcam capture.
/// No host producer needs a Session once the scene is live.
fn emulator_owns_scene(device_id: &DeviceId, runtime: &CameraRuntimeSnapshot) -> bool {
    device_id.namespace() == DeviceNamespace::AndroidEmulator
        && runtime.state == CameraRuntimeState::Active
        && runtime.pending_source.is_none()
        && runtime.active_source.is_some()
}

fn requires_retained_lease(
    device_id: &DeviceId,
    runtime: &CameraRuntimeSnapshot,
    requested: Option<CameraSourceKind>,
) -> bool {
    // App instances own their synthetic camera for the life of the app. A selection
    // leaves no host capture or media producer for a Session to retain.
    if device_id.is_instance() || runtime.state == CameraRuntimeState::Off {
        return false;
    }
    if runtime.state == CameraRuntimeState::Pending || runtime.pending_source.is_some() {
        return true;
    }
    let kind = requested.or_else(|| runtime.active_source.as_ref().map(|source| source.kind));
    kind != Some(CameraSourceKind::Image) && !emulator_owns_scene(device_id, runtime)
}

fn require_ownership(
    expected: Option<&CameraLeaseOwnership>,
    current: Option<&CameraLeaseOwnership>,
    device_id: &DeviceId,
) -> TrailResult<()> {
    if expected.is_none() || expected == current {
        return Ok(());
    }
    Err(stale(device_id))
}

fn require_mutation_session(result: &CameraMutationResult, access: &DeviceSessionAccess) -> TrailResult<()> {
    if result.device_id == *access.device_id()
        && result.session_id == access.session_id()
        && result.generation == access.generation()
    {
        return Ok(());
    }
    Err(stale(access.device_id()))
}

fn require_same_session(
    (device_id, session_id, generation): (&DeviceId, &str, u64),
    access: &DeviceSessionAccess,
    message: &'static str,
) -> TrailResult<()> {
    if device_id == access.device_id() && session_id == access.session_id() && generation == access.generation() {
        return Ok(());
    }
    Err(TrailError::new(TrailErrorCode::SessionStale, message))
}

fn released_emulator_scene(result: &CameraMutationResult) -> bool {
    let report = &result.report;
    emulator_owns_scene(&result.device_id, &report.current)
        && report.operation == CameraMutationOperation::ReleaseRuntime
        && report.disposition == CameraTransactionDisposition::Unchanged
        && report.failure.is_none()
        && report.rollback_failure.is_none()
        && report.current == report.previous
}

fn require_completion(result: &CameraMutationResult, completion: Completion) -> TrailResult<()> {
    let current = &result.report.current;
    match completion {
        Completion::Remove => {
            // A boot-time source cannot leave the running device: the clear stages the neutral
            // boot and reports the source live until the restart.
            let waits_for_restart = current
                .diagnostic
                .as_ref()
                .is_some_and(|diagnostic| diagnostic.code.ends_with("_clear_requires_cold_boot"));
            if current.state != CameraRuntimeState::Off && !waits_for_restart {
                return Err(TrailError::new(
                    TrailErrorCode::Internal,
                    "Camera clear returned without removing Camera intent.",
                ));
            }
        }
        Completion::DetachWhenConfigured
            if current.state == CameraRuntimeState::Active && !released_emulator_scene(result) =>
        {
            return Err(TrailError::new(
                TrailErrorCode::Internal,
                "Camera release returned with a producer still active.",
            ));
        }
        Completion::DetachWhenConfigured | Completion::SourceDriven(_) => {}
    }
    Ok(())
}

fn log_cleanup_failure(error: &TrailError, device_id: &DeviceId, context: &str) {
    LOG.debug(
        "Camera cleanup failed",
        &[
            ("context", LogValue::private(context)),
            ("device", LogValue::id(device_id)),
            ("error", LogValue::error(error)),
        ],
    );
}

fn log_reread_failure(error: &TrailError, device_id: &DeviceId) {
    LOG.debug(
        "Camera producer health reread failed",
        &[("device_id", LogValue::id(device_id)), ("error", LogValue::error(error))],
    );
}

fn stale(device_id: &DeviceId) -> TrailError {
    TrailError::new(TrailErrorCode::SessionStale, "The Camera lifecycle request targets a stale Session generation.")
        .detail("deviceId", device_id.as_str())
}

fn cancelled(device_id: &DeviceId) -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The Camera lifecycle mutation was cancelled.")
        .detail("deviceId", device_id.as_str())
}

fn unavailable() -> TrailError {
    TrailError::new(TrailErrorCode::DaemonUnavailable, "The daemon is stopping Camera lifecycle admission.")
        .retryable(true)
}

/// The controller as a part of the daemon that keeps devices busy.
pub(crate) struct Camera(pub(crate) Arc<DaemonCameraController>);

#[async_trait]
impl DaemonFeature for Camera {
    fn blocks_retirement(&self) -> bool {
        let state = self.0.lock();
        !state.stop_releases.is_empty()
            || state.entries.values().any(|entry| match entry {
                Entry::Transition(transition) => !transition.passive,
                Entry::Stable(stable) => stable.retained_ownership().is_some(),
            })
    }

    async fn settle_device(&self, transition: &DeviceTransition) -> TrailResult<()> {
        self.0.prepare_for_device_transition(&transition.device_id).await?;
        if transition.device_id.is_instance() {
            self.0.lock().live.remove(&transition.device_id);
            self.0.states.forget(&transition.device_id);
        }
        Ok(())
    }

    async fn devices_observed(&self, snapshot: &DeviceDiscoverySnapshot) {
        self.0.devices_observed(snapshot);
    }

    fn shutdown_stage(&self) -> ShutdownStage {
        ShutdownStage::Camera
    }

    async fn shutdown(&self) {
        self.0.shutdown().await;
    }
}
