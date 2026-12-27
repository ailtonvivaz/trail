//! One device's Session: its generations, leases, claims, the order of its changes, and its
//! retirement, quarantine and recovery.
//!
//! The state lives behind one lock that is never held across an `await`. Every operation reads
//! the state, lets go, awaits, takes it again and checks it is still on the same generation
//! before it goes on, so an operation that waited never acts on a Session that changed under it.

#[cfg(test)]
mod application_readability_tests;
mod applications;
mod device;
mod lifecycle;
mod live_input;
mod mutations;
mod output;
mod screen_output;
mod signals;
#[cfg(test)]
mod tests;
mod video_trace;

use std::collections::{HashMap, HashSet, VecDeque};
use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};

use tokio::sync::oneshot;
use tokio_util::sync::CancellationToken;
use trail_application::SessionApplicationContext;
use trail_base::{DeviceEnvironment, DeviceId, SharedClock, SharedIdGenerator, TrailError, TrailErrorCode};
use trail_device::{DeviceOwnership, DeviceOwnershipRegistry, DeviceRestoreCoordinator, DeviceRestoreLedger};
use trail_logging::{Area, Logger};
use trail_runtime::{
    ApplicationSelectionKey, CleanupFailure, ConfirmableEffect, DeviceSessionConnection, GenerationToken,
    ScreenReaderPointerShaper, ScreenTouchHub, ScreenVideoTimeline, SessionClaimKind, SessionClaimSnapshot,
    SessionHealth, SessionLifecycleState, SessionOwnerRequest, SessionOwnerSnapshot, SessionReadiness, SessionSnapshot,
    SessionUsageFacts, SessionUsagePhase,
};
use trail_stream::{
    RuntimeLifecycleClaimContext, RuntimeLifecycleEvent, RuntimeLifecycleEventSink, RuntimeLifecycleOwnerContext,
    RuntimeLifecycleTerminal, RuntimeLifecycleTerminalReason, RuntimeLifecycleTransition, RuntimeSessionLifecyclePhase,
};

use super::device_usage_keeper::UsageChangeHub;
use super::passive_session_access::SessionGenerationHub;
use super::session_handle::DeviceSessionAccess;
use super::session_lease_change::{SessionLeaseChange, SessionLeaseChangeKind, SessionLeaseChangeSink};
use super::slot_task::SlotTask;
use super::{RuntimePolicy, SessionAdapter};

static LOG: Logger = Logger::new(Area::Runtime, "session");

/// Which lease of which generation an operation runs under.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(crate) struct LeaseIdentity {
    pub(crate) selection: ApplicationSelectionKey,
    pub(crate) token: GenerationToken,
    pub(crate) lease_id: String,
}

/// A lease granted by a slot, with the access that operates under it.
pub(crate) struct LeaseGrant {
    pub(crate) identity: LeaseIdentity,
    pub(crate) access: DeviceSessionAccess,
}

/// A grant on its way to a waiter. A waiter that went away before taking it gives the lease back.
pub(crate) struct GrantDelivery {
    grant: Option<LeaseGrant>,
    slot: Weak<SessionSlot>,
}

impl GrantDelivery {
    fn new(grant: LeaseGrant, slot: Weak<SessionSlot>) -> Self {
        Self { grant: Some(grant), slot }
    }

    /// The grant, now the waiter's to release.
    pub(crate) fn take(mut self) -> LeaseGrant {
        // `grant` is only ever taken here, by value: it is present.
        self.grant.take().expect("a delivered grant is taken once")
    }

    /// The lease of a grant nobody took, for its slot to release while it holds its state.
    fn into_unclaimed(mut self) -> LeaseIdentity {
        // As `take`: the grant is present until one of the two consumes it.
        self.grant.take().expect("a delivered grant is taken once").identity
    }
}

impl Drop for GrantDelivery {
    fn drop(&mut self) {
        let Some(grant) = self.grant.take() else { return };
        let Some(slot) = self.slot.upgrade() else { return };
        // Dropped with the waiter's receiver, outside the slot: give the lease back.
        slot.release(&grant.identity);
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Phase {
    Vacant,
    Creating,
    Ready,
    Retiring,
    Quarantined,
    Closed,
}

#[derive(Debug, Clone)]
struct PlannedGeneration {
    attempt_id: String,
    session_id: String,
    ordinal: u64,
    created_at: u64,
    correlation_id: String,
    initiating_owner: Option<RuntimeLifecycleOwnerContext>,
}

struct CreationWaiter {
    owner: SessionOwnerRequest,
    owner_id: String,
    requested_at: u64,
    sender: oneshot::Sender<Result<GrantDelivery, TrailError>>,
}

struct CreationContext {
    planned: PlannedGeneration,
    accepts_waiters: bool,
    waiters: HashMap<String, CreationWaiter>,
    task: Option<SlotTask>,
}

#[derive(Debug, Clone)]
struct LeaseRecord {
    lease_id: String,
    owner: SessionOwnerSnapshot,
}

#[derive(Debug, Clone)]
struct ClaimRecord {
    claim_id: String,
    kind: SessionClaimKind,
    lease_id: String,
    owner_id: String,
    acquired_at: u64,
}

type CancelLongOperation = Arc<dyn Fn() + Send + Sync>;
type RetireLongOperation = Arc<dyn Fn(TrailError, RuntimeLifecycleTerminalReason) + Send + Sync>;

#[derive(Clone)]
struct LongOperationRecord {
    operation_id: String,
    lease_id: String,
    cancel: CancelLongOperation,
    /// The Session is retired under the operation; without it the operation is only cancelled.
    retire: Option<RetireLongOperation>,
}

struct ReadyContext {
    token: GenerationToken,
    connection: Arc<dyn DeviceSessionConnection>,
    application_context: Option<SessionApplicationContext>,
    created_at: u64,
    leases: HashMap<String, LeaseRecord>,
    claims: HashMap<String, ClaimRecord>,
    long_operations: HashMap<String, LongOperationRecord>,
    idle_since: Option<u64>,
    health: SessionHealth,
    /// What the person confirmed in this Session, each effect with its subject; gone with the
    /// Session, never persisted.
    confirmed_effects: HashSet<(ConfirmableEffect, Option<String>)>,
}

struct RetirementContext {
    token: GenerationToken,
    created_at: u64,
    started_at: u64,
    deadline: u64,
    correlation_id: String,
    trigger_error: TrailError,
    triggering_owner: Option<RuntimeLifecycleOwnerContext>,
    task: Option<SlotTask>,
}

struct QuarantineContext {
    planned: PlannedGeneration,
    token: Option<GenerationToken>,
    failure: TrailError,
    correlation_id: String,
    recovery_deadline: Option<u64>,
    recovery_correlation_id: Option<String>,
    recovery_started_at: Option<u64>,
    recovery_task: Option<SlotTask>,
}

struct DeferredInvalidation {
    lease: LeaseIdentity,
    reason: TrailError,
}

struct PassiveCall {
    token: GenerationToken,
    cancel: tokio::task::AbortHandle,
}

/// What runs once the caller of a dropped Session handle would have closed it.
pub(crate) type DeferredClose = Box<dyn FnOnce() + Send>;

struct SlotState {
    /// This daemon's hold on the device among the Trails on this host: taken before a generation is
    /// created and kept after its Session ends (an agent driving the device from the CLI does not
    /// lose it between commands). Given back when the slot closes (daemon shutdown, device stopped
    /// or restarted by Trail), when the device stops outside Trail
    /// (`release_ownership_of_stopped_device`), or when another Trail asks for it (`surrender`).
    ownership: Option<Box<dyn DeviceOwnership>>,
    /// Another Trail asked for the device: let it go as soon as no generation runs on it.
    surrendering: bool,
    /// Whether the ownership was earned: a Session reached ready on it, or this daemon booted the
    /// device. On a virtual device only earned ownership outlives the Session; an open that failed
    /// (a stopped device, a setup error) leaves nothing behind. A physical device follows
    /// `usage_requested` alone: while the user's request stands, an open that failed keeps the
    /// hold for the next try. Letting go between tries would raise a holder change per try, which
    /// wakes the keeper at once (a retry storm) and lets another Trail take the device in the gap.
    ownership_earned: bool,
    /// Another Trail held the device, or it was disconnected, since the last generation: the next
    /// creation tells the adapter (`SessionAdapter::device_returned`).
    device_left_since_last_generation: bool,
    /// Whether the user asked this daemon to keep using the device (`RuntimeCoordinator::use_device`).
    /// A physical device's ownership is its use: with no request, a slot that goes vacant lets the
    /// device go even when the ownership was earned. A virtual device's ownership stays sticky.
    usage_requested: bool,

    phase: Phase,
    phase_entered_at: u64,
    next_generation: u64,
    next_mutation_sequence: u64,
    last_started_mutation_sequence: u64,
    creation: Option<CreationContext>,
    ready: Option<ReadyContext>,
    retirement: Option<RetirementContext>,
    quarantine: Option<QuarantineContext>,
    transition_waiters: HashMap<String, oneshot::Sender<Result<(), TrailError>>>,
    owner_drain_waiters: HashMap<String, oneshot::Sender<()>>,
    mutation_queue: VecDeque<mutations::PendingMutation>,
    running_mutation: Option<mutations::RunningMutation>,
    /// Mutations whose generation retired while they ran, by sequence, until their task returns.
    orphaned_mutations: HashMap<u64, mutations::OrphanedMutation>,
    deferred_invalidation: Option<DeferredInvalidation>,
    /// A retirement to a better route of the device, waiting for the input mutations running or
    /// queued and the finite operations in flight to drain (never cuts an agent action or read).
    /// Cleared by any retirement or shutdown.
    deferred_route_retirement: Option<TrailError>,
    /// Leases of the ready generation that carry one finite operation
    /// (`RuntimeCoordinator::with_session`): a snapshot, a tap, a wait. A route move waits for them;
    /// a long-held lease (mirror) never counts.
    finite_operation_leases: HashSet<String>,
    shutdown_requested: bool,
    shutdown_error: Option<TrailError>,
    shutdown_terminal_reason: RuntimeLifecycleTerminalReason,
    last_failure: Option<TrailError>,
    cleanup_failures: Vec<CleanupFailure>,
    selections: HashMap<ApplicationSelectionKey, String>,
    stale_release_count: u64,
    retired_leases: HashMap<LeaseIdentity, LeaseRecord>,
    next_passive_call_id: u64,
    /// Calls in flight through a `PassiveSessionAccess`, cancelled when their generation retires.
    passive_calls: HashMap<u64, PassiveCall>,
    /// Timelines of the videos recording this device: every input dispatched through the Session
    /// lands on them, whoever sent it.
    video_timelines: Vec<Arc<ScreenVideoTimeline>>,
    /// Pointer gestures in progress, by gesture id, until they end on a video's timeline.
    pointer_traces: HashMap<String, video_trace::PointerTrace>,
}

/// The boot a restart inside the Session brought, for its own generation only.
#[derive(Debug, Clone)]
struct RestartedBoot {
    session_id: String,
    boot_identity: String,
}

/// Everything a slot is built from.
pub(crate) struct SessionSlotConfiguration {
    pub(crate) device_id: DeviceId,
    pub(crate) daemon_boot_id: String,
    pub(crate) adapter: Arc<dyn SessionAdapter>,
    pub(crate) policy: RuntimePolicy,
    pub(crate) clock: SharedClock,
    pub(crate) id_generator: SharedIdGenerator,
    pub(crate) lifecycle_sink: Arc<dyn RuntimeLifecycleEventSink>,
    pub(crate) lease_change_sink: Arc<dyn SessionLeaseChangeSink>,
    pub(crate) ownership_registry: Arc<dyn DeviceOwnershipRegistry>,
    pub(crate) restore_ledger: Arc<dyn DeviceRestoreLedger>,
    pub(crate) generation_hub: Arc<SessionGenerationHub>,
    /// Ticks when the use axis may have changed: the Session's phase, its finite operations or its
    /// client leases (`RuntimeCoordinator::usage_changes`).
    pub(crate) usage_changed: Arc<dyn Fn() + Send + Sync>,
}

pub(crate) struct SessionSlot {
    me: Weak<SessionSlot>,
    device_id: DeviceId,
    daemon_boot_id: String,
    adapter: Arc<dyn SessionAdapter>,
    policy: RuntimePolicy,
    clock: SharedClock,
    id_generator: SharedIdGenerator,
    lifecycle_sink: Arc<dyn RuntimeLifecycleEventSink>,
    lease_change_sink: Arc<dyn SessionLeaseChangeSink>,
    usage_changed: Arc<dyn Fn() + Send + Sync>,
    ownership_registry: Arc<dyn DeviceOwnershipRegistry>,
    /// Where this slot publishes its generations for passive companions.
    generation_hub: Arc<SessionGenerationHub>,
    /// Fans out "the selected application changed" to the connections
    /// (`SessionConnectionContext::selection_changes`).
    selection_changes: Arc<UsageChangeHub>,
    /// The restore ledger of this device, run at acquisition, end of the Session and daemon
    /// shutdown.
    restore: Arc<DeviceRestoreCoordinator>,
    restarted_boot: Mutex<Option<RestartedBoot>>,
    /// The touches of this device's actions, for its open screen streams.
    touch_hub: Arc<ScreenTouchHub>,
    last_touch: Arc<output::LastTouch>,
    /// Live one-finger pointers held back while the screen reader decides what they are. Locked
    /// before the state, never the other way round.
    pointer_shaper: Mutex<ScreenReaderPointerShaper>,
    state: Mutex<SlotState>,
}

impl fmt::Debug for SessionSlot {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SessionSlot").field("device_id", &self.device_id).finish_non_exhaustive()
    }
}

impl SessionSlot {
    pub(crate) fn new(configuration: SessionSlotConfiguration) -> Arc<Self> {
        let now = configuration.clock.now();
        let restore = Arc::new(DeviceRestoreCoordinator::new(
            configuration.device_id.clone(),
            configuration.restore_ledger,
            configuration.clock.clone(),
            configuration.policy.retirement_deadline_nanoseconds,
        ));
        Arc::new_cyclic(|me| Self {
            me: me.clone(),
            device_id: configuration.device_id,
            daemon_boot_id: configuration.daemon_boot_id,
            adapter: configuration.adapter,
            policy: configuration.policy,
            clock: configuration.clock,
            id_generator: configuration.id_generator,
            lifecycle_sink: configuration.lifecycle_sink,
            lease_change_sink: configuration.lease_change_sink,
            usage_changed: configuration.usage_changed,
            ownership_registry: configuration.ownership_registry,
            generation_hub: configuration.generation_hub,
            selection_changes: Arc::new(UsageChangeHub::new()),
            restore,
            restarted_boot: Mutex::new(None),
            touch_hub: Arc::new(ScreenTouchHub::new()),
            last_touch: Arc::default(),
            pointer_shaper: Mutex::new(ScreenReaderPointerShaper::new()),
            state: Mutex::new(SlotState {
                ownership: None,
                surrendering: false,
                ownership_earned: false,
                device_left_since_last_generation: false,
                usage_requested: false,
                phase: Phase::Vacant,
                phase_entered_at: now,
                next_generation: 0,
                next_mutation_sequence: 0,
                last_started_mutation_sequence: 0,
                creation: None,
                ready: None,
                retirement: None,
                quarantine: None,
                transition_waiters: HashMap::new(),
                owner_drain_waiters: HashMap::new(),
                mutation_queue: VecDeque::new(),
                running_mutation: None,
                orphaned_mutations: HashMap::new(),
                deferred_invalidation: None,
                deferred_route_retirement: None,
                finite_operation_leases: HashSet::new(),
                shutdown_requested: false,
                shutdown_error: None,
                shutdown_terminal_reason: RuntimeLifecycleTerminalReason::DaemonShutdown,
                last_failure: None,
                cleanup_failures: Vec::new(),
                selections: HashMap::new(),
                stale_release_count: 0,
                retired_leases: HashMap::new(),
                next_passive_call_id: 0,
                passive_calls: HashMap::new(),
                video_timelines: Vec::new(),
                pointer_traces: HashMap::new(),
            }),
        })
    }

    fn lock(&self) -> MutexGuard<'_, SlotState> {
        // Every change to the state is completed before the lock is let go; a panic in between is
        // a bug that already failed its caller.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn arc(&self) -> Arc<SessionSlot> {
        // A method of the slot runs through a strong reference, so the slot is alive.
        self.me.upgrade().expect("a slot method runs on a live slot")
    }

    /// The Session's clock, for operations built on `DeviceSessionAccess` (the element wait) that
    /// share the synchronization engine and must keep its time base.
    pub(crate) fn runtime_clock(&self) -> SharedClock {
        self.clock.clone()
    }

    fn make_id(&self, prefix: &str) -> String {
        self.id_generator.make_id(prefix)
    }

    // MARK: - Ownership and use

    /// Whether this daemon holds the device.
    pub(crate) fn holds_ownership(&self) -> bool {
        self.lock().ownership.is_some()
    }

    /// Whether this daemon holds the device with no generation on it.
    pub(crate) fn holds_ownership_while_vacant(&self) -> bool {
        let state = self.lock();
        state.phase == Phase::Vacant && state.ownership.is_some()
    }

    /// Keeps the device a boot by this daemon claimed (`RuntimeCoordinator::start_device`). A slot
    /// that holds it already, or is closed, gives the claim back.
    pub(crate) fn adopt_ownership(&self, claim: Box<dyn DeviceOwnership>) {
        let mut state = self.lock();
        if state.ownership.is_some() || state.phase == Phase::Closed {
            drop(state);
            claim.release();
            return;
        }
        state.ownership = Some(claim);
        state.ownership_earned = true;
    }

    /// Marks the use request for the keeper's open, unless the keeper's task was cancelled. The
    /// check runs under the slot's lock, in the same step as the write: a withdrawal cancels the
    /// task before it clears the flag, so a task that was already cancelled can never set it again
    /// after the clear. Fails `cancelled` so the keeper does not open.
    pub(crate) fn request_usage_for_keeper(&self, cancelled: &CancellationToken) -> Result<(), TrailError> {
        let mut state = self.lock();
        if cancelled.is_cancelled() {
            return Err(cancellation_error());
        }
        state.usage_requested = true;
        Ok(())
    }

    /// Whether the user's request to keep using the device is on (the keeper's task may be opening).
    #[cfg(test)]
    pub(crate) fn is_usage_requested(&self) -> bool {
        self.lock().usage_requested
    }

    /// Records whether the user asked to keep using the device. Withdrawing the request on a
    /// vacant physical slot gives the ownership back at once; a Session still running hands it
    /// back when it goes vacant (`transition`).
    pub(crate) fn set_usage_requested(&self, requested: bool) {
        let mut state = self.lock();
        state.usage_requested = requested;
        // The leases left are passive from here on: the generation is idle from now.
        let idles = !requested
            && state.phase == Phase::Ready
            && state
                .ready
                .as_ref()
                .is_some_and(|context| context.idle_since.is_none() && !self.has_retaining_lease(&state, context));
        if idles && let Some(context) = state.ready.as_mut() {
            context.idle_since = Some(self.clock.now());
        }
        if !requested
            && state.phase == Phase::Vacant
            && state.ownership.is_some()
            && self.device_id.namespace().environment() == DeviceEnvironment::Physical
        {
            self.give_ownership_back(&mut state);
        }
    }

    /// What the use axis reads from this slot: the Session's phase, how many finite operations
    /// run on it, and whether a client someone runs (CLI, MCP, Desktop) holds a lease that is not
    /// one finite operation.
    pub(crate) fn usage_facts(&self) -> SessionUsageFacts {
        use trail_runtime::SessionClientKindExt;
        let state = self.lock();
        let phase = match state.phase {
            Phase::Vacant => SessionUsagePhase::Vacant,
            Phase::Creating => SessionUsagePhase::Opening,
            Phase::Ready => SessionUsagePhase::Ready,
            Phase::Retiring | Phase::Quarantined => SessionUsagePhase::Ending,
            Phase::Closed => SessionUsagePhase::Closed,
        };
        let has_client_lease = state.phase == Phase::Ready
            && state.ready.as_ref().is_some_and(|context| {
                context.leases.values().any(|lease| {
                    lease.owner.client_kind.is_presence() && !state.finite_operation_leases.contains(&lease.lease_id)
                })
            });
        SessionUsageFacts { phase, finite_operations: state.finite_operation_leases.len(), has_client_lease }
    }

    /// Lets the device go for another Trail that asked for it, from any phase, without waiting: a
    /// vacant slot lets go now; a ready Session retires and a starting one is cancelled, letting go
    /// once vacant; a quarantined slot recovers and lets go when recovery ends, proven or not (the
    /// user asked for the device; the other Trail clears what is left when it opens its Session).
    /// Idempotent: the ownership watch calls it on every tick until the device is gone. Returns
    /// where the slot is, or `None` once it no longer holds the device.
    pub(crate) fn surrender(self: &Arc<Self>, reason: TrailError) -> Option<trail_device::DeviceReleasePhase> {
        let mut state = self.lock();
        if state.ownership.is_none() {
            state.surrendering = false;
            return None;
        }
        state.surrendering = true;
        state.device_left_since_last_generation = true;
        match state.phase {
            Phase::Vacant | Phase::Closed => {
                self.give_ownership_back(&mut state);
                None
            }
            Phase::Ready | Phase::Creating => {
                self.invalidate_in(&mut state, reason);
                Some(trail_device::DeviceReleasePhase::Retiring)
            }
            Phase::Retiring => Some(trail_device::DeviceReleasePhase::Retiring),
            Phase::Quarantined => {
                let correlation_id = self.make_id("correlation");
                self.start_quarantine_recovery_if_needed(&mut state, correlation_id);
                Some(trail_device::DeviceReleasePhase::Recovering)
            }
        }
    }

    /// Lets the device go when it stopped outside Trail while no generation ran on it. A physical
    /// device the user asked to use is unplugged, not stopped: it stays held for its reconnection,
    /// so another Trail cannot take it in the gap.
    pub(crate) fn release_ownership_of_stopped_device(&self) {
        let mut state = self.lock();
        if state.phase != Phase::Vacant || state.ownership.is_none() {
            return;
        }
        if self.device_id.namespace().environment() == DeviceEnvironment::Physical && state.usage_requested {
            return;
        }
        self.give_ownership_back(&mut state);
    }

    /// Whether the Trail that asked for the device still does: a request withdrawn or expired while
    /// the Session was ending leaves the device here, as kept ownership.
    fn surrender_still_wanted(&self, state: &mut SlotState) -> bool {
        if !state.surrendering {
            return false;
        }
        if self.ownership_registry.foreign_holder(&self.device_id).is_none() {
            state.surrendering = false;
            return false;
        }
        true
    }

    /// The registry logs each release; the Runtime has nothing to add.
    fn give_ownership_back(&self, state: &mut SlotState) {
        let Some(held) = state.ownership.take() else { return };
        state.surrendering = false;
        state.device_left_since_last_generation = true;
        held.release();
    }

    pub(crate) fn selected_application_id_for_owner(&self, owner: &SessionOwnerRequest) -> Option<String> {
        let key = ApplicationSelectionKey::new(owner.client_kind, &owner.client_instance_id);
        self.lock().selections.get(&key).cloned()
    }

    /// The application `key` selected or, with none of its own, the one the device's view shows.
    fn selected_application_id_for_token(
        &self,
        token: &GenerationToken,
        key: &ApplicationSelectionKey,
    ) -> Option<String> {
        let state = self.lock();
        if state.ready.as_ref().map(|context| &context.token) != Some(token) {
            return None;
        }
        state.selections.get(key).or_else(|| state.selections.get(&ApplicationSelectionKey::Shared)).cloned()
    }

    /// The boot `token`'s generation runs on now: the token's own until a restart inside the
    /// Session boots the device again.
    pub(crate) fn current_boot_identity(&self, token: &GenerationToken) -> String {
        let restarted = self.restarted_boot.lock().unwrap_or_else(PoisonError::into_inner).clone();
        match restarted {
            Some(restarted) if restarted.session_id == token.session_id => restarted.boot_identity,
            _ => token.boot_identity.clone(),
        }
    }

    // MARK: - Snapshot

    pub(crate) fn snapshot(&self) -> Option<SessionSnapshot> {
        let state = self.lock();
        let last_failure = state.last_failure.as_ref().map(|failure| failure.code);
        match state.phase {
            Phase::Vacant | Phase::Closed => None,
            Phase::Creating => state.creation.as_ref().map(|creation| SessionSnapshot {
                device_id: self.device_id.clone(),
                session_id: creation.planned.session_id.clone(),
                daemon_boot_id: self.daemon_boot_id.clone(),
                generation: creation.planned.ordinal,
                boot_identity: None,
                state: SessionLifecycleState::Creating,
                readiness: SessionReadiness::Probing,
                owners: Vec::new(),
                claims: Vec::new(),
                refcount: 0,
                health: SessionHealth::Unknown,
                created_monotonic_nanoseconds: creation.planned.created_at,
                idle_since_monotonic_nanoseconds: None,
                last_failure,
                stale_release_count: state.stale_release_count,
                passive_companions: 0,
            }),
            Phase::Ready => state.ready.as_ref().map(|context| {
                let mut owners: Vec<SessionOwnerSnapshot> =
                    context.leases.values().map(|lease| lease.owner.clone()).collect();
                owners.sort_by(|a, b| a.owner_id.cmp(&b.owner_id));
                let mut claims: Vec<SessionClaimSnapshot> = context
                    .claims
                    .values()
                    .map(|claim| SessionClaimSnapshot {
                        claim_id: claim.claim_id.clone(),
                        kind: claim.kind,
                        owner_id: claim.owner_id.clone(),
                    })
                    .collect();
                claims.sort_by(|a, b| a.claim_id.cmp(&b.claim_id));
                SessionSnapshot {
                    device_id: self.device_id.clone(),
                    session_id: context.token.session_id.clone(),
                    daemon_boot_id: self.daemon_boot_id.clone(),
                    generation: context.token.ordinal,
                    boot_identity: Some(context.token.boot_identity.clone()),
                    state: SessionLifecycleState::Ready,
                    readiness: SessionReadiness::Ready,
                    owners,
                    claims,
                    refcount: context.leases.len(),
                    health: context.health,
                    created_monotonic_nanoseconds: context.created_at,
                    idle_since_monotonic_nanoseconds: context.idle_since,
                    last_failure,
                    stale_release_count: state.stale_release_count,
                    passive_companions: self.generation_hub.companion_count(&self.device_id),
                }
            }),
            Phase::Retiring => state.retirement.as_ref().map(|retirement| SessionSnapshot {
                device_id: self.device_id.clone(),
                session_id: retirement.token.session_id.clone(),
                daemon_boot_id: self.daemon_boot_id.clone(),
                generation: retirement.token.ordinal,
                boot_identity: Some(retirement.token.boot_identity.clone()),
                state: SessionLifecycleState::Retiring,
                readiness: SessionReadiness::Failed,
                owners: Vec::new(),
                claims: Vec::new(),
                refcount: 0,
                health: SessionHealth::Degraded,
                created_monotonic_nanoseconds: retirement.created_at,
                idle_since_monotonic_nanoseconds: Some(retirement.started_at),
                last_failure,
                stale_release_count: state.stale_release_count,
                passive_companions: 0,
            }),
            Phase::Quarantined => state.quarantine.as_ref().map(|quarantine| SessionSnapshot {
                device_id: self.device_id.clone(),
                session_id: quarantine.planned.session_id.clone(),
                daemon_boot_id: self.daemon_boot_id.clone(),
                generation: quarantine.planned.ordinal,
                boot_identity: quarantine.token.as_ref().map(|token| token.boot_identity.clone()),
                state: SessionLifecycleState::Quarantined,
                readiness: SessionReadiness::Failed,
                owners: Vec::new(),
                claims: Vec::new(),
                refcount: 0,
                health: SessionHealth::Failed,
                created_monotonic_nanoseconds: quarantine.planned.created_at,
                idle_since_monotonic_nanoseconds: None,
                last_failure: Some(quarantine.failure.code),
                stale_release_count: state.stale_release_count,
                passive_companions: 0,
            }),
        }
    }

    /// Whether `lease`'s generation is still the ready one (it was not retired under the lease).
    pub(crate) fn generation_is_live(&self, lease: &LeaseIdentity) -> bool {
        let state = self.lock();
        state.phase == Phase::Ready && state.ready.as_ref().is_some_and(|context| context.token == lease.token)
    }

    // MARK: - Validation and errors

    fn validate(&self, state: &SlotState, lease: &LeaseIdentity) -> Result<(), TrailError> {
        self.ready_lease(state, lease).map(|_| ())
    }

    /// The ready context and the lease's record, when `lease` belongs to the ready generation.
    fn ready_lease<'a>(
        &self,
        state: &'a SlotState,
        lease: &LeaseIdentity,
    ) -> Result<(&'a ReadyContext, &'a LeaseRecord), TrailError> {
        if state.phase != Phase::Ready {
            return Err(self.stale_session_error());
        }
        let Some(context) = state.ready.as_ref() else { return Err(self.stale_session_error()) };
        if context.token != lease.token {
            return Err(self.stale_session_error());
        }
        let Some(record) = context.leases.get(&lease.lease_id) else { return Err(self.stale_session_error()) };
        Ok((context, record))
    }

    fn validate_completed_output(&self, lease: &LeaseIdentity, token: &GenerationToken) -> Result<(), TrailError> {
        self.completed_output_in(&self.lock(), lease, token)
    }

    /// Whether a read that finished on `token` may still be handed to `lease`.
    fn completed_output_in(
        &self,
        state: &SlotState,
        lease: &LeaseIdentity,
        token: &GenerationToken,
    ) -> Result<(), TrailError> {
        match (state.phase, state.ready.as_ref()) {
            (Phase::Ready, Some(context))
                if context.token == *token && context.leases.contains_key(&lease.lease_id) =>
            {
                Ok(())
            }
            _ => Err(self.stale_session_error()),
        }
    }

    fn stale_session_error(&self) -> TrailError {
        TrailError::new(TrailErrorCode::SessionStale, "The Session lease no longer belongs to the active generation.")
            .detail("deviceId", self.device_id.as_str())
    }

    fn observation_stale_error(&self, reason: &str) -> TrailError {
        TrailError::new(TrailErrorCode::ObservationStale, "The perception observation overlapped a Session mutation.")
            .retryable(true)
            .detail("deviceId", self.device_id.as_str())
            .detail("reason", reason)
    }

    // MARK: - Lifecycle records

    fn transition(&self, state: &mut SlotState, destination: Phase, record: TransitionRecord) {
        if state.phase == destination {
            return;
        }
        if destination == Phase::Ready {
            state.ownership_earned = true;
        }
        let lets_go = destination == Phase::Closed
            || (destination == Phase::Vacant
                && (self.surrender_still_wanted(state)
                    || if self.device_id.namespace().environment() == DeviceEnvironment::Physical {
                        !state.usage_requested
                    } else {
                        !state.ownership_earned
                    }));
        if lets_go {
            self.give_ownership_back(state);
        }
        let occurred_at = record.timestamp.unwrap_or_else(|| self.clock.now());
        let source = state.phase;
        let transition_duration = duration(state.phase_entered_at, occurred_at);
        state.phase = destination;
        state.phase_entered_at = occurred_at;
        (self.usage_changed)();
        self.record_lifecycle(LifecycleRecord {
            transition: RuntimeLifecycleTransition::Session {
                from: lifecycle_phase(source),
                to: lifecycle_phase(destination),
            },
            token: None,
            session_id: record.session_id,
            generation: record.generation,
            correlation_id: record.correlation_id,
            timestamp: Some(occurred_at),
            duration_nanoseconds: Some(transition_duration),
            owner: record.owner,
            lease_id: record.lease_id,
            claim: None,
            terminal: record.terminal,
        });
    }

    /// Who-uses-the-device's record of a lease starting or ending (`SessionLeaseChange`).
    fn record_lease_change(&self, kind: SessionLeaseChangeKind, lease: &LeaseRecord, timestamp: u64) {
        (self.usage_changed)();
        self.lease_change_sink.record(SessionLeaseChange {
            kind,
            device_id: self.device_id.clone(),
            lease_id: lease.lease_id.clone(),
            owner: lease.owner.clone(),
            timestamp_monotonic_nanoseconds: timestamp,
        });
    }

    fn record_lifecycle(&self, record: LifecycleRecord) {
        let session_id = record.token.as_ref().map(|token| token.session_id.clone()).or(record.session_id);
        let generation = record.token.as_ref().map(|token| token.ordinal).or(record.generation);
        self.lifecycle_sink.record(RuntimeLifecycleEvent {
            timestamp_monotonic_nanoseconds: record.timestamp.unwrap_or_else(|| self.clock.now()),
            duration_nanoseconds: record.duration_nanoseconds,
            daemon_boot_id: self.daemon_boot_id.clone(),
            device_id: self.device_id.clone(),
            session_id,
            generation,
            correlation_id: record.correlation_id,
            owner: record.owner,
            lease_id: record.lease_id,
            claim: record.claim,
            transition: record.transition,
            terminal: record.terminal,
        });
    }

    fn current_lifecycle_identity(state: &SlotState) -> (Option<String>, Option<u64>) {
        match state.phase {
            Phase::Creating => (
                state.creation.as_ref().map(|creation| creation.planned.session_id.clone()),
                state.creation.as_ref().map(|creation| creation.planned.ordinal),
            ),
            Phase::Ready => (
                state.ready.as_ref().map(|context| context.token.session_id.clone()),
                state.ready.as_ref().map(|context| context.token.ordinal),
            ),
            Phase::Retiring => (
                state.retirement.as_ref().map(|retirement| retirement.token.session_id.clone()),
                state.retirement.as_ref().map(|retirement| retirement.token.ordinal),
            ),
            Phase::Quarantined => (
                state.quarantine.as_ref().map(|quarantine| quarantine.planned.session_id.clone()),
                state.quarantine.as_ref().map(|quarantine| quarantine.planned.ordinal),
            ),
            Phase::Vacant | Phase::Closed => (None, None),
        }
    }

    fn current_lifecycle_correlation_id(&self, state: &SlotState) -> String {
        let known = match state.phase {
            Phase::Creating => state.creation.as_ref().map(|creation| creation.planned.correlation_id.clone()),
            Phase::Ready => state.ready.as_ref().and_then(|context| {
                context
                    .leases
                    .values()
                    .min_by(|a, b| a.lease_id.cmp(&b.lease_id))
                    .map(|lease| lease.owner.correlation_id.clone())
            }),
            Phase::Retiring => state.retirement.as_ref().map(|retirement| retirement.correlation_id.clone()),
            Phase::Quarantined => state.quarantine.as_ref().map(|quarantine| {
                quarantine.recovery_correlation_id.clone().unwrap_or_else(|| quarantine.correlation_id.clone())
            }),
            Phase::Vacant | Phase::Closed => None,
        };
        known.unwrap_or_else(|| self.make_id("correlation"))
    }
}

/// The fields of a phase change's lifecycle event.
#[derive(Default)]
struct TransitionRecord {
    session_id: Option<String>,
    generation: Option<u64>,
    correlation_id: String,
    timestamp: Option<u64>,
    owner: Option<RuntimeLifecycleOwnerContext>,
    lease_id: Option<String>,
    terminal: Option<RuntimeLifecycleTerminal>,
}

/// The fields of one lifecycle event.
struct LifecycleRecord {
    transition: RuntimeLifecycleTransition,
    token: Option<GenerationToken>,
    session_id: Option<String>,
    generation: Option<u64>,
    correlation_id: String,
    timestamp: Option<u64>,
    duration_nanoseconds: Option<u64>,
    owner: Option<RuntimeLifecycleOwnerContext>,
    lease_id: Option<String>,
    claim: Option<RuntimeLifecycleClaimContext>,
    terminal: Option<RuntimeLifecycleTerminal>,
}

impl LifecycleRecord {
    fn new(transition: RuntimeLifecycleTransition, correlation_id: String) -> Self {
        Self {
            transition,
            token: None,
            session_id: None,
            generation: None,
            correlation_id,
            timestamp: None,
            duration_nanoseconds: None,
            owner: None,
            lease_id: None,
            claim: None,
            terminal: None,
        }
    }
}

fn terminal(
    reason: RuntimeLifecycleTerminalReason,
    error_code: Option<TrailErrorCode>,
    cause_codes: Vec<TrailErrorCode>,
    resource_absence_proven: Option<bool>,
) -> RuntimeLifecycleTerminal {
    RuntimeLifecycleTerminal { reason, error_code, cause_codes, resource_absence_proven }
}

fn lifecycle_phase(phase: Phase) -> RuntimeSessionLifecyclePhase {
    match phase {
        Phase::Vacant => RuntimeSessionLifecyclePhase::Vacant,
        Phase::Creating => RuntimeSessionLifecyclePhase::Creating,
        Phase::Ready => RuntimeSessionLifecyclePhase::Ready,
        Phase::Retiring => RuntimeSessionLifecyclePhase::Retiring,
        Phase::Quarantined => RuntimeSessionLifecyclePhase::Quarantined,
        Phase::Closed => RuntimeSessionLifecyclePhase::Closed,
    }
}

fn lifecycle_owner(owner: &SessionOwnerSnapshot) -> RuntimeLifecycleOwnerContext {
    RuntimeLifecycleOwnerContext { owner_id: owner.owner_id.clone(), client_kind: owner.client_kind }
}

fn lifecycle_claim(claim: &ClaimRecord) -> RuntimeLifecycleClaimContext {
    RuntimeLifecycleClaimContext { claim_id: claim.claim_id.clone(), kind: claim.kind }
}

fn duration(start: u64, end: u64) -> u64 {
    end.saturating_sub(start)
}

fn adding_durations(lhs: u64, rhs: u64) -> u64 {
    lhs.saturating_add(rhs)
}

fn terminal_reason(error: &TrailError) -> RuntimeLifecycleTerminalReason {
    match error.code {
        TrailErrorCode::Cancelled => RuntimeLifecycleTerminalReason::Cancelled,
        TrailErrorCode::DaemonUnavailable => RuntimeLifecycleTerminalReason::DaemonShutdown,
        TrailErrorCode::DeviceChanged | TrailErrorCode::DeviceNotFound | TrailErrorCode::DeviceNotReady => {
            RuntimeLifecycleTerminalReason::DeviceChanged
        }
        TrailErrorCode::RunnerBuildFailed
        | TrailErrorCode::RunnerInstallFailed
        | TrailErrorCode::RunnerUnavailable
        | TrailErrorCode::RunnerIncompatible => RuntimeLifecycleTerminalReason::RunnerUnavailable,
        _ => RuntimeLifecycleTerminalReason::Invalidated,
    }
}

/// What a caller that went away hears, when anyone still listens: its operation was cancelled.
pub(crate) fn cancellation_error() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The operation was cancelled.")
}

/// Whether a generation retired for `failure` can be replaced by a working one: its Runner is
/// gone, answers another build or broke its channel, and the next generation installs and starts
/// it again. A device that went away, or a fence that ran out of time, is not fixed by opening
/// once more, and the caller hears about it at once.
pub(crate) fn new_generation_may_recover(failure: &TrailError) -> bool {
    use trail_device::DeviceDisconnection;
    if failure.is_device_disconnection() {
        return false;
    }
    matches!(
        failure.code,
        TrailErrorCode::RunnerUnavailable
            | TrailErrorCode::RunnerIncompatible
            | TrailErrorCode::ProtocolMismatch
            | TrailErrorCode::Unauthenticated
    )
}

fn is_contained(error: &TrailError) -> bool {
    use trail_runtime::SessionComponentFailure;
    error.spares_session()
}
