//! The Runtime's authority over every device's Session: admission, device transitions, use on
//! demand, exclusive agent control and shutdown.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::fmt;
use std::future::Future;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;
use trail_base::this_host;

use tokio::sync::watch;
use tokio::task::JoinSet;
use trail_base::{
    Buffering, ContinuousRuntimeClock, DeviceEnvironment, DeviceId, DeviceNamespace, EventStream, OnDrop, OwnedTask,
    RuntimeDeadlineOutcome, SharedClock, SharedIdGenerator, TrailError, TrailErrorCode, TrailResult,
    UuidRuntimeIdGenerator, capability_of, event_stream, monotonic_deadline, runtime_deadline, with_runtime_deadline,
};
use trail_device::{
    DeviceDeleteResult, DeviceDisconnection, DeviceDiscovery, DeviceDiscoveryProvider, DeviceDiscoverySnapshot,
    DeviceHolder, DeviceLifecycleCoordinator, DeviceObservedState, DeviceOwnership, DeviceOwnershipRegistry,
    DevicePresentationProvider, DevicePresentationReceipt, DeviceReleasePhase, DeviceRestartResult,
    DeviceRestoreLedger, DeviceShellArtProviding, DeviceShellFrameDiagnosis, DeviceShellFrameRepairResult,
    DeviceShellFrameRepairing, DeviceStartResult, DeviceStopResult, InMemoryDeviceRestoreLedger,
    UnsharedDeviceOwnershipRegistry,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    CleanupFailure, DeviceShellFrameProvider, DeviceUsage, DeviceUsageState, PlatformDeviceFrame,
    RuntimeShutdownReport, ScreenReaderState, SessionClientKind, SessionClientKindExt, SessionLifecycleState,
    SessionOperationKind, SessionOwnerRequest, SessionSnapshot, SessionUsageFacts, SessionUsagePhase,
};
use trail_stream::{NoopRuntimeLifecycleEventSink, RuntimeLifecycleEventSink, RuntimeLifecycleTerminalReason};

use super::device_control::{
    DeviceControlChanges, DeviceControlCoordinator, DeviceControlHolder, DeviceControlLeaseReleaseSink,
    DeviceControlState,
};
use super::device_usage_keeper::{
    DeviceAvailabilitySignal, DeviceUsageEntry, DeviceUsageKeeper, DeviceUsageKeeperHost, DeviceUsageKeeperTiming,
    DeviceUsageOutcome, UsageChangeHub,
};
use super::passive_session_access::{SessionGenerationEvent, SessionGenerationHub};
use super::session_handle::{DeviceSessionAccess, SessionHandle};
use super::session_lease_change::{NoopSessionLeaseChangeSink, SessionLeaseChangeSink};
use super::session_slot::{SessionSlot, SessionSlotConfiguration, new_generation_may_recover};
use super::slot_task::deadline_unless_cancelled;
use super::{DeviceRecovery, RuntimePolicy, SessionAdapter};

static LOG: Logger = Logger::new(Area::Runtime, "session");

/// The operation of the lease the use request holds.
const USE_OPERATION: &str = "device.use";

/// The adapter of a device in a lifecycle transition, and its slot when the transition took it out.
type AdmittedTransition = (Arc<dyn SessionAdapter>, Option<Arc<SessionSlot>>);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum AdmissionPhase {
    Accepting,
    Draining,
    Closed,
}

struct AdmissionState {
    phase: AdmissionPhase,
    slots: HashMap<DeviceId, Arc<SessionSlot>>,
    device_transitions: HashSet<DeviceId>,
    shutdown: Option<watch::Receiver<Option<RuntimeShutdownReport>>>,
    power_watch: Option<OwnedTask<()>>,
}

/// What a `RuntimeCoordinator` is made of. `new` fills in the defaults: the default policy, the
/// continuous clock, random identifiers, no lifecycle or lease-change sink, no other Trail to meet
/// and an in-memory restore ledger.
pub struct RuntimeCoordinatorConfiguration {
    pub daemon_boot_id: String,
    pub adapters: Vec<Arc<dyn SessionAdapter>>,
    pub policy: RuntimePolicy,
    pub clock: SharedClock,
    pub id_generator: SharedIdGenerator,
    pub lifecycle_sink: Arc<dyn RuntimeLifecycleEventSink>,
    pub lease_change_sink: Arc<dyn SessionLeaseChangeSink>,
    pub ownership: Arc<dyn DeviceOwnershipRegistry>,
    /// What Trail changed on devices and must put back; shared by every device's Session slot.
    pub restore_ledger: Arc<dyn DeviceRestoreLedger>,
}

impl RuntimeCoordinatorConfiguration {
    pub fn new(daemon_boot_id: impl Into<String>, adapters: Vec<Arc<dyn SessionAdapter>>) -> Self {
        Self {
            daemon_boot_id: daemon_boot_id.into(),
            adapters,
            policy: RuntimePolicy::DEFAULT,
            clock: Arc::new(ContinuousRuntimeClock),
            id_generator: Arc::new(UuidRuntimeIdGenerator),
            lifecycle_sink: Arc::new(NoopRuntimeLifecycleEventSink),
            lease_change_sink: Arc::new(NoopSessionLeaseChangeSink),
            ownership: Arc::new(UnsharedDeviceOwnershipRegistry::new()),
            restore_ledger: Arc::new(InMemoryDeviceRestoreLedger::new()),
        }
    }
}

/// A device whose stop could not be confirmed by `release_ownership_of_stopped_devices`.
#[derive(Debug, Clone)]
pub struct OwnershipStopUnconfirmed {
    pub device_id: DeviceId,
    pub error: TrailError,
}

/// What `release_ownership_of_stopped_devices` did: devices let go, and devices whose stop could not
/// be confirmed (kept; the caller logs why).
#[derive(Debug, Clone, Default)]
pub struct OwnershipStopReport {
    pub released: Vec<DeviceId>,
    pub unconfirmed: Vec<OwnershipStopUnconfirmed>,
}

/// The error of a finite operation, with whether it retired the generation it ran on.
struct FiniteOperationFailure {
    error: TrailError,
    generation_ended: bool,
}

#[derive(Debug, Clone, Copy)]
enum DeviceTransition {
    Stop,
    Prepare,
    Restart,
    Delete,
}

impl DeviceTransition {
    fn raw_value(self) -> &'static str {
        match self {
            Self::Stop => "stop",
            Self::Prepare => "prepare",
            Self::Restart => "restart",
            Self::Delete => "delete",
        }
    }

    fn session_end_message(self) -> &'static str {
        match self {
            Self::Stop => "The device is transitioning to a stopped state.",
            Self::Prepare => "The device is being prepared.",
            Self::Restart => "The device is restarting.",
            Self::Delete => "The device is being deleted.",
        }
    }
}

pub struct RuntimeCoordinator {
    me: Weak<RuntimeCoordinator>,
    daemon_boot_id: String,
    adapters: HashMap<DeviceNamespace, Arc<dyn SessionAdapter>>,
    discovery: DeviceDiscovery,
    policy: RuntimePolicy,
    clock: SharedClock,
    id_generator: SharedIdGenerator,
    lifecycle_sink: Arc<dyn RuntimeLifecycleEventSink>,
    lease_change_sink: Arc<dyn SessionLeaseChangeSink>,
    device_control: Arc<DeviceControlCoordinator>,
    ownership: Arc<dyn DeviceOwnershipRegistry>,
    restore_ledger: Arc<dyn DeviceRestoreLedger>,
    /// Generations of every device's Session for passive companions; outlives replaced slots.
    generation_hub: Arc<SessionGenerationHub>,
    device_lifecycle: DeviceLifecycleCoordinator,
    admission: Mutex<AdmissionState>,
    /// Created on the first use request, then kept for the Runtime's life.
    usage_keeper: Mutex<Option<Arc<DeviceUsageKeeper>>>,
    /// A tick when a device may be reachable again, for the keeper's reconnection.
    device_availability: Arc<DeviceAvailabilitySignal>,
    /// A tick when a use request or its state changed (`usage_changes`).
    usage_hub: Arc<UsageChangeHub>,
    /// A tick when someone opened a physical device on purpose (`session_openings`).
    session_opening_hub: UsageChangeHub,
}

impl fmt::Debug for RuntimeCoordinator {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("RuntimeCoordinator").field("daemon_boot_id", &self.daemon_boot_id).finish_non_exhaustive()
    }
}

fn draining_or_closed() -> TrailError {
    TrailError::new(TrailErrorCode::DaemonUnavailable, "The Runtime is draining or closed.").retryable(true)
}

fn no_adapter_for_namespace(device_id: &DeviceId) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "No Session adapter is available for this device namespace.")
        .detail("namespace", device_id.namespace().as_str())
}

fn no_adapter_serves(device_id: &DeviceId) -> TrailError {
    TrailError::new(TrailErrorCode::DeviceNotFound, "No adapter serves the requested device namespace.")
        .detail("deviceId", device_id.as_str())
}

impl RuntimeCoordinator {
    /// How long a boot waits for another Trail to let go of the stopped device it is starting.
    const BOOT_TAKE_OVER_TIMEOUT_NANOSECONDS: u64 = 10_000_000_000;

    pub fn new(configuration: RuntimeCoordinatorConfiguration) -> TrailResult<Arc<Self>> {
        if configuration.daemon_boot_id.is_empty() {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Daemon boot ID must not be empty."));
        }
        let mut by_namespace: HashMap<DeviceNamespace, Arc<dyn SessionAdapter>> = HashMap::new();
        for adapter in &configuration.adapters {
            let namespace = adapter.namespace();
            if by_namespace.contains_key(&namespace) {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "Only one active Session adapter is allowed per device namespace.",
                )
                .detail("namespace", namespace.as_str()));
            }
            by_namespace.insert(namespace, adapter.clone());
        }
        let providers: Vec<Arc<dyn DeviceDiscoveryProvider>> =
            configuration.adapters.iter().map(|adapter| adapter.clone() as Arc<dyn DeviceDiscoveryProvider>).collect();
        let device_control = DeviceControlCoordinator::new(
            configuration.clock.clone(),
            configuration.id_generator.clone(),
            DeviceControlState::DEFAULT_GRACE_NANOSECONDS,
        );
        let lease_change_sink: Arc<dyn SessionLeaseChangeSink> =
            Arc::new(DeviceControlLeaseReleaseSink::new(configuration.lease_change_sink, device_control.clone()));
        Ok(Arc::new_cyclic(|me| Self {
            me: me.clone(),
            daemon_boot_id: configuration.daemon_boot_id,
            adapters: by_namespace,
            discovery: DeviceDiscovery::new(providers),
            policy: configuration.policy,
            clock: configuration.clock,
            id_generator: configuration.id_generator,
            lifecycle_sink: configuration.lifecycle_sink,
            lease_change_sink,
            device_control,
            ownership: configuration.ownership,
            restore_ledger: configuration.restore_ledger,
            generation_hub: Arc::new(SessionGenerationHub::new()),
            device_lifecycle: DeviceLifecycleCoordinator::new(),
            admission: Mutex::new(AdmissionState {
                phase: AdmissionPhase::Accepting,
                slots: HashMap::new(),
                device_transitions: HashSet::new(),
                shutdown: None,
                power_watch: None,
            }),
            usage_keeper: Mutex::new(None),
            device_availability: Arc::new(DeviceAvailabilitySignal::default()),
            usage_hub: Arc::new(UsageChangeHub::new()),
            session_opening_hub: UsageChangeHub::new(),
        }))
    }

    fn admission(&self) -> MutexGuard<'_, AdmissionState> {
        self.admission.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn arc(&self) -> Arc<Self> {
        // Every method runs through a strong reference to the coordinator.
        self.me.upgrade().expect("a coordinator method runs on a live coordinator")
    }

    fn existing_slot(&self, device_id: &DeviceId) -> Option<Arc<SessionSlot>> {
        self.admission().slots.get(device_id).cloned()
    }

    // MARK: - Exclusive agent control

    /// Current single-agent exclusive control holder for `device_id`, or `None` when free.
    pub fn device_control_holder(&self, device_id: &DeviceId) -> Option<DeviceControlHolder> {
        self.device_control.holder(device_id)
    }

    /// The withdrawal must be synchronous and must not call back into the Session.
    pub fn with_instance_discard_access<T>(
        &self,
        id: &DeviceId,
        caller: Option<&SessionOwnerRequest>,
        withdraw: impl FnOnce() -> T,
    ) -> TrailResult<T> {
        id.require_instance()?;
        self.device_control.with_discard_access(id, caller, withdraw)
    }

    /// All devices currently held by a single agent.
    pub fn all_device_control_holders(&self) -> HashMap<DeviceId, DeviceControlHolder> {
        self.device_control.all_holders()
    }

    /// Immediately clears any active agent control reservation on `device_id` (human Take Over or
    /// explicit control release). Returns the previous holder, or `None` when already free.
    pub fn release_device_control(&self, device_id: &DeviceId) -> Option<DeviceControlHolder> {
        self.device_control.release_control(device_id)
    }

    /// The devices whose exclusive agent control holder changed.
    pub fn device_control_changes(&self) -> DeviceControlChanges {
        self.device_control.changes()
    }

    // MARK: - Ownership among the Trails of this host

    /// The other Trail on this host that owns `device_id`, when one does.
    pub fn foreign_holder(&self, device_id: &DeviceId) -> Option<DeviceHolder> {
        self.ownership.foreign_holder(device_id)
    }

    /// A signal each time another Trail may have taken or let go of a device (`foreign_holder`
    /// answers who holds it now).
    pub fn holder_changes(&self) -> EventStream<()> {
        self.ownership.holder_changes()
    }

    /// The devices this daemon owns, now and after every change (`DeviceOwnershipRegistry`).
    pub fn owned_devices(&self) -> EventStream<BTreeSet<DeviceId>> {
        self.ownership.owned_devices()
    }

    /// Lets go of the devices this daemon keeps without a Session that `snapshot` reports stopped,
    /// once a fresh read confirms it (a snapshot read while the device was booting must not take a
    /// boot's ownership away). The power watch does it for platforms with a cheap power read; this
    /// covers the others (Android) from the daemon's device observation. A device in a Trail start
    /// or restart is left alone. Devices whose state could not be read stay owned and are reported.
    pub async fn release_ownership_of_stopped_devices(
        &self,
        snapshot: &DeviceDiscoverySnapshot,
    ) -> OwnershipStopReport {
        let stopped: HashSet<DeviceId> = snapshot
            .devices
            .iter()
            .filter(|device| device.observed_state == DeviceObservedState::Stopped)
            .map(|device| device.device_id.clone())
            .collect();
        if stopped.is_empty() {
            return OwnershipStopReport::default();
        }
        let slots: Vec<(DeviceId, Arc<SessionSlot>)> = {
            let state = self.admission();
            state
                .slots
                .iter()
                .filter(|(device_id, _)| stopped.contains(*device_id) && !state.device_transitions.contains(*device_id))
                .map(|(device_id, slot)| (device_id.clone(), slot.clone()))
                .collect()
        };
        let mut report = OwnershipStopReport::default();
        for (device_id, slot) in slots {
            if !slot.holds_ownership_while_vacant() {
                continue;
            }
            let Some(adapter) = self.adapters.get(&device_id.namespace()) else { continue };
            let confirmed = match adapter.live_power_state(&device_id).await {
                Some(power) => power,
                None => match adapter.resolve_device(&device_id).await {
                    Ok(device) => device.observed_state,
                    Err(error) => {
                        report.unconfirmed.push(OwnershipStopUnconfirmed { device_id, error });
                        continue;
                    }
                },
            };
            if confirmed != DeviceObservedState::Stopped || self.admission().device_transitions.contains(&device_id) {
                continue;
            }
            slot.release_ownership_of_stopped_device();
            report.released.push(device_id);
        }
        report
    }

    /// Takes `device_id` over from the other Trail on this host that owns it, at the user's
    /// request: that Trail ends its Session and lets go, and the device stays for this daemon's
    /// next Session. Returns the previous holder, `None` when nobody else owned it.
    pub async fn take_over_device(&self, device_id: &DeviceId) -> TrailResult<Option<DeviceHolder>> {
        self.ownership
            .request_release(device_id, self.policy.retirement_deadline_nanoseconds.saturating_add(10_000_000_000))
            .await
    }

    /// Lets the other Trails on this host take a device over: when one asks, the device's Session
    /// here ends with `device_in_use`, so its clients say who has it instead of reconnecting, and
    /// the device goes once no generation runs on it. The watch asks again on every tick until it
    /// does.
    pub fn start_ownership_watch(&self) {
        let coordinator = self.me.clone();
        let ownership = self.ownership.clone();
        self.ownership.watch_release_requests(Arc::new(move |device_id: DeviceId, requester: DeviceHolder| {
            let coordinator = coordinator.clone();
            let ownership = ownership.clone();
            Box::pin(async move {
                let Some(coordinator) = coordinator.upgrade() else { return };
                let slot = coordinator.existing_slot(&device_id);
                // The other Trail takes the device: this daemon's request goes first, or the keeper
                // would reopen the Session the moment it ends. Nothing reconnects after Take Over.
                if let Some(keeper) = coordinator.usage_keeper_if_created() {
                    keeper.withdraw(&device_id, false).await;
                }
                if let Some(slot) = &slot {
                    slot.set_usage_requested(false);
                }
                let Some(slot) = slot.filter(|slot| slot.holds_ownership()) else {
                    // The registry asks only about devices it still holds: with no slot holding
                    // it, a boot claim is on its way to the slot (`keep`), which surrenders on the
                    // next tick.
                    ownership.report_release_phase(&device_id, DeviceReleasePhase::Retiring);
                    return;
                };
                let phase = slot.surrender(requester.in_use_error(
                    &device_id,
                    Some(concat!("Another Trail on ", this_host!(), " took this device over.")),
                ));
                if let Some(phase) = phase {
                    ownership.report_release_phase(&device_id, phase);
                }
            })
        }));
    }

    // MARK: - Devices

    pub async fn discover_devices(&self) -> DeviceDiscoverySnapshot {
        let mut snapshot = self.discovery.discover().await;
        // What Trail could not put back on a device stays visible (`restore_pending`).
        let slots: Vec<Arc<SessionSlot>> = self.admission().slots.values().cloned().collect();
        let pending: Vec<_> = slots.iter().flat_map(|slot| slot.restore_pending_diagnostics()).collect();
        if !pending.is_empty() {
            snapshot.diagnostics.extend(pending);
        }
        snapshot
    }

    /// Starts the device. The Trail that starts a device owns it from boot, before any Session,
    /// so another Trail cannot take it in between, and a stopped device another Trail still held
    /// is taken over; a device already started is not taken by starting it. `cold_boot` skips the
    /// saved boot snapshot of a virtual device that keeps one (Android Emulator).
    pub async fn start_device(&self, device_id: &DeviceId, cold_boot: bool) -> TrailResult<DeviceStartResult> {
        let coordinator = self.arc();
        let target = device_id.clone();
        self.device_lifecycle
            .start(device_id.clone(), async move {
                let (adapter, _) = coordinator.begin_device_transition(&target, false)?;
                let _transition = coordinator.end_device_transition_on_drop(&target);
                let claim = coordinator.claim_for_boot(&target, &adapter).await;
                match adapter.start_device_with_cold_boot(&target, cold_boot).await {
                    Ok(result) => {
                        if let Some(claim) = claim {
                            if result.already_started {
                                claim.release();
                            } else {
                                coordinator.keep(claim, &target);
                            }
                        }
                        Ok(result)
                    }
                    Err(error) => {
                        if let Some(claim) = claim {
                            claim.release();
                        }
                        Err(error)
                    }
                }
            })
            .await
    }

    /// The device for a boot this daemon makes: whoever starts a device owns it. A stopped device
    /// another Trail still holds (kept ownership, a quarantine) is asked for first, the way Take
    /// Over asks; a started device is never taken by starting it. Ownership never stops a boot: a
    /// claim that cannot be taken leaves the device to its first Session, which reports
    /// `device_in_use` where the user acts on it; the registry logs why.
    async fn claim_for_boot(
        &self,
        device_id: &DeviceId,
        adapter: &Arc<dyn SessionAdapter>,
    ) -> Option<Box<dyn DeviceOwnership>> {
        if self.existing_slot(device_id).is_some_and(|slot| slot.holds_ownership()) {
            return None;
        }
        if self.ownership.foreign_holder(device_id).is_some() {
            if !Self::is_stopped(device_id, adapter).await {
                return None;
            }
            // The registry logged the request and why it failed (`request_release`).
            if self.ownership.request_release(device_id, Self::BOOT_TAKE_OVER_TIMEOUT_NANOSECONDS).await.is_err() {
                return None;
            }
        }
        // Another Trail took it between the check and the claim, or the shared folder failed: the
        // boot goes on unowned (see above); the next open surfaces the cause.
        self.ownership.acquire(device_id).ok()
    }

    /// Whether the device is stopped now, by a fresh read; `false` when it cannot be read.
    async fn is_stopped(device_id: &DeviceId, adapter: &Arc<dyn SessionAdapter>) -> bool {
        if let Some(power) = adapter.live_power_state(device_id).await {
            return power == DeviceObservedState::Stopped;
        }
        adapter
            .resolve_device(device_id)
            .await
            .is_ok_and(|device| device.observed_state == DeviceObservedState::Stopped)
    }

    /// Hands a lifecycle operation's claim to the device's slot, creating it during the device transition.
    fn keep(&self, claim: Box<dyn DeviceOwnership>, device_id: &DeviceId) {
        let slot = {
            let mut state = self.admission();
            match state.slots.get(device_id) {
                Some(existing) => Some(existing.clone()),
                None => match (state.phase, self.adapters.get(&device_id.namespace())) {
                    (AdmissionPhase::Accepting, Some(adapter)) => {
                        let slot = self.make_slot(device_id, adapter.clone());
                        state.slots.insert(device_id.clone(), slot.clone());
                        Some(slot)
                    }
                    _ => None,
                },
            }
        };
        match slot {
            Some(slot) => slot.adopt_ownership(claim),
            None => claim.release(),
        }
    }

    /// Fence the last Session before an instance engine disposes of its app. The instance
    /// registry has withdrawn the ID, so a new generation can no longer attach.
    pub async fn retire_instance(&self, device_id: &DeviceId) -> TrailResult<()> {
        if !device_id.is_instance() {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "An app instance ID is required."));
        }
        if let Some(keeper) = self.usage_keeper_if_created() {
            keeper.withdraw(device_id, true).await;
        }
        let (_, slot) = self.begin_device_transition(device_id, true)?;
        let _transition = self.end_device_transition_on_drop(device_id);
        Self::retire(slot, device_id, DeviceTransition::Stop).await?;
        self.device_control.device_stopped(device_id);
        Ok(())
    }

    pub async fn stop_device(&self, device_id: &DeviceId) -> TrailResult<DeviceStopResult> {
        let coordinator = self.arc();
        let target = device_id.clone();
        self.device_lifecycle
            .stop(device_id.clone(), async move {
                // A stopped device is not in use: the request goes, or the retired slot would keep
                // the ownership for a use nobody holds.
                if let Some(keeper) = coordinator.usage_keeper_if_created() {
                    keeper.withdraw(&target, true).await;
                }
                if let Some(slot) = coordinator.existing_slot(&target) {
                    slot.set_usage_requested(false);
                }
                let (adapter, slot) = coordinator.begin_device_transition(&target, true)?;
                let _transition = coordinator.end_device_transition_on_drop(&target);
                Self::retire(slot, &target, DeviceTransition::Stop).await?;
                coordinator.device_control.device_stopped(&target);
                adapter.stop_device(&target).await
            })
            .await
    }

    /// Deletes a virtual device: stops it first when it is on (the Session slot is fenced and
    /// retired exactly like `stop_device`), then the adapter removes it from the host. Refused when
    /// another Trail holds the device. Serializes with start/stop/restart of the same device.
    pub async fn delete_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDeleteResult> {
        if device_id.namespace().environment() == DeviceEnvironment::Physical {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Only a virtual device can be deleted.")
                .detail("deviceId", device_id.as_str()));
        }
        if let Some(holder) = self.ownership.foreign_holder(device_id) {
            return Err(holder.in_use_error(
                device_id,
                Some(concat!(
                    "Another Trail on ",
                    this_host!(),
                    " is using this device. Ask it to let go (take over the device), then delete it."
                )),
            ));
        }
        let coordinator = self.arc();
        let target = device_id.clone();
        self.device_lifecycle
            .delete(device_id.clone(), async move {
                if let Some(keeper) = coordinator.usage_keeper_if_created() {
                    keeper.withdraw(&target, true).await;
                }
                if let Some(slot) = coordinator.existing_slot(&target) {
                    slot.set_usage_requested(false);
                }
                let (adapter, slot) = coordinator.begin_device_transition(&target, true)?;
                let _transition = coordinator.end_device_transition_on_drop(&target);
                Self::retire(slot, &target, DeviceTransition::Delete).await?;
                coordinator.device_control.device_stopped(&target);
                let stopped = adapter.stop_device(&target).await?;
                let deleted = adapter.delete_device(&target).await?;
                Ok(DeviceDeleteResult {
                    device_id: deleted.device_id,
                    was_running: !stopped.already_stopped || deleted.was_running,
                })
            })
            .await
    }

    pub async fn check_preparation(&self, device_id: &DeviceId) -> TrailResult<()> {
        if let Some(holder) = self.ownership.foreign_holder(device_id) {
            return Err(holder.in_use_error(device_id, None));
        }
        self.adapters
            .get(&device_id.namespace())
            .ok_or_else(|| no_adapter_for_namespace(device_id))?
            .check_preparation(device_id)
            .await
    }

    /// The service directory belongs to a tunnel generation. Retire it, prepare under an exclusive
    /// claim, then open a fresh generation before admitting other clients. A standing use request
    /// rejoins it and a directed preparation leaves no persistent use request behind.
    pub async fn prepare_device(&self, device_id: &DeviceId) -> TrailResult<()> {
        let coordinator = self.arc();
        let target = device_id.clone();
        self.device_lifecycle
            .prepare(device_id.clone(), async move {
                let (adapter, slot) = coordinator.begin_device_transition(&target, true)?;
                let _transition = coordinator.end_device_transition_on_drop(&target);
                let _let_go = coordinator.usage_keeper_if_created().and_then(|keeper| keeper.let_go(&target));
                Self::retire(slot, &target, DeviceTransition::Prepare).await?;
                let claim = coordinator.ownership.acquire(&target)?;
                if let Err(error) = adapter.prepare_device(&target).await {
                    claim.release();
                    return Err(error);
                }
                coordinator.keep(claim, &target);
                let slot = coordinator.existing_slot(&target).ok_or_else(draining_or_closed)?;
                let owner = SessionOwnerRequest::new(
                    SessionClientKind::Daemon,
                    format!("daemon-{}", coordinator.daemon_boot_id),
                    "device.prepare",
                    coordinator.id_generator.make_id("correlation"),
                    None,
                )?;
                let grant = slot.open_prepared(&owner).await?;
                let handle = SessionHandle::new(slot, grant, None);
                coordinator.session_opening_hub.notify();
                handle.close();
                Ok(())
            })
            .await
    }

    /// Check the adapter before any client of the Session prepares for a reboot.
    pub fn check_restart(&self, device_id: &DeviceId) -> TrailResult<()> {
        self.adapters
            .get(&device_id.namespace())
            .ok_or_else(|| no_adapter_for_namespace(device_id))?
            .check_restart(device_id)
    }

    /// Whether `restart_device` would keep the device's Session (a ready Session whose platform
    /// restarts inside it), so a caller keeps what rides that Session (the screen stream).
    pub fn restart_keeps_session(&self, device_id: &DeviceId) -> bool {
        self.existing_slot(device_id).is_some_and(|slot| slot.can_restart_in_session())
    }

    /// Restarts the device. A ready Session whose platform restarts inside it
    /// (`DeviceRestartInSessionConnection`) keeps its generation and leases through the reboot,
    /// so the mirror shows the boot. Otherwise the device restarts the way `stop_device` stops it:
    /// the Session slot is fenced and retired first, then the adapter restarts the device. It
    /// serializes with start/stop of the same device; new Sessions wait out the transition.
    pub async fn restart_device(&self, device_id: &DeviceId) -> TrailResult<DeviceRestartResult> {
        self.check_restart(device_id)?;
        let coordinator = self.arc();
        let target = device_id.clone();
        self.device_lifecycle
            .restart(device_id.clone(), async move {
                // A use request outlives the reboot: the keeper sees its Session end, shows
                // Reconnecting and reopens once the device is started again.
                let (adapter, _) = coordinator.begin_device_transition(&target, false)?;
                let _transition = coordinator.end_device_transition_on_drop(&target);
                if let Some(current) = coordinator.existing_slot(&target)
                    && let Some(restarted) = current.restart_in_session().await?
                {
                    // The Session and its leases ride through the reboot, so the agent keeps the
                    // device.
                    return Ok(restarted);
                }
                let _let_go = coordinator.usage_keeper_if_created().and_then(|keeper| keeper.let_go(&target));
                let slot = coordinator.admission().slots.remove(&target);
                Self::retire(slot, &target, DeviceTransition::Restart).await?;
                coordinator.device_control.device_stopped(&target);
                // The retired slot let the device go; the boot that follows is this daemon's.
                let claim = coordinator.claim_for_boot(&target, &adapter).await;
                match adapter.restart_device(&target).await {
                    Ok(result) => {
                        if let Some(claim) = claim {
                            coordinator.keep(claim, &target);
                        }
                        Ok(result)
                    }
                    Err(error) => {
                        if let Some(claim) = claim {
                            claim.release();
                        }
                        Err(error)
                    }
                }
            })
            .await
    }

    /// Retires the slot removed by a device transition and proves its resources are gone before
    /// the adapter changes the device's power state.
    async fn retire(
        slot: Option<Arc<SessionSlot>>,
        device_id: &DeviceId,
        transition: DeviceTransition,
    ) -> TrailResult<()> {
        let Some(slot) = slot else { return Ok(()) };
        let failures = slot
            .shutdown(
                TrailError::new(TrailErrorCode::DeviceChanged, transition.session_end_message())
                    .retryable(true)
                    .detail("deviceId", device_id.as_str()),
                RuntimeLifecycleTerminalReason::DeviceTransition,
            )
            .await;
        if failures.is_empty() {
            return Ok(());
        }
        let mut error = TrailError::new(
            TrailErrorCode::RunnerUnavailable,
            format!("The Session could not prove resource absence before device {}.", transition.raw_value()),
        )
        .retryable(true)
        .detail("deviceId", device_id.as_str());
        for failure in failures.iter().take(8) {
            error =
                error.detail("cleanupResource", failure.resource.as_str()).detail("cleanupCode", failure.code.as_str());
        }
        error.causes = failures.iter().map(|failure| failure.code).collect();
        // Turning a virtual device off ends whatever its Session left in it, so a Session that could
        // not be proved gone is no reason to keep the device on.
        if !matches!(transition, DeviceTransition::Restart)
            && device_id.namespace().environment() != DeviceEnvironment::Physical
        {
            LOG.warning(
                "The device turns off with its Session's cleanup unproven",
                &[("device", LogValue::id(device_id.as_str())), ("error", LogValue::private(&error))],
            );
            return Ok(());
        }
        Err(error)
    }

    // MARK: - Device shell and presentation

    /// The device's portrait shell from host metadata, without a Session
    /// (`DeviceShellFrameProvider`). `None` when the adapter has no shell for the device.
    pub async fn resolve_shell_frame(&self, device_id: &DeviceId) -> TrailResult<Option<PlatformDeviceFrame>> {
        let Some(adapter) = self.adapters.get(&device_id.namespace()) else { return Err(no_adapter_serves(device_id)) };
        let Some(provider) = capability_of::<dyn DeviceShellFrameProvider, _>(adapter) else { return Ok(None) };
        provider.resolve_shell_frame(device_id).await
    }

    /// Every hardware profile whose shell art Trail downloaded, across the adapters that download
    /// it (`DeviceShellArtProviding`), sorted and unique.
    pub async fn downloaded_shell_art(&self) -> Vec<String> {
        let mut profiles = BTreeSet::new();
        for provider in self.adapters.values().filter_map(capability_of::<dyn DeviceShellArtProviding, _>) {
            profiles.extend(provider.downloaded_shell_art().await);
        }
        profiles.into_iter().collect()
    }

    /// Yields after any adapter's shell art download lands.
    pub fn shell_art_changes(&self) -> EventStream<()> {
        let providers: Vec<Arc<dyn DeviceShellArtProviding>> =
            self.adapters.values().filter_map(capability_of::<dyn DeviceShellArtProviding, _>).collect();
        let (sender, stream) = event_stream(Buffering::Newest(1));
        // No adapter downloads art: nothing will ever land, and an ended signal would be reopened
        // over and over by its observer. The stream stays open until its consumer drops it.
        if providers.is_empty() {
            let held = sender.clone();
            sender.on_termination(move |_| drop(held));
            return stream;
        }
        let relay = sender.clone();
        let task = OwnedTask::spawn(async move {
            let mut relays = JoinSet::new();
            for provider in providers {
                let relay = relay.clone();
                relays.spawn(async move {
                    let mut changes = provider.shell_art_changes();
                    while changes.next().await.is_some() {
                        relay.send(());
                    }
                });
            }
            while relays.join_next().await.is_some() {}
            relay.finish();
        });
        sender.on_termination(move |_| drop(task));
        stream
    }

    /// Why the device has, or lacks, its shell (`DeviceShellFrameRepairing`). Read-only.
    pub async fn diagnose_shell_frame(&self, device_id: &DeviceId) -> TrailResult<DeviceShellFrameDiagnosis> {
        self.shell_frame_repairer(device_id)?.diagnose_shell_frame(device_id).await
    }

    /// Rewrites the device's host configuration so it has its shell, only when `confirmed`;
    /// unconfirmed, it returns the plan without writing.
    pub async fn repair_shell_frame(
        &self,
        device_id: &DeviceId,
        confirmed: bool,
    ) -> TrailResult<DeviceShellFrameRepairResult> {
        self.shell_frame_repairer(device_id)?.repair_shell_frame(device_id, confirmed).await
    }

    fn shell_frame_repairer(&self, device_id: &DeviceId) -> TrailResult<Arc<dyn DeviceShellFrameRepairing>> {
        let Some(adapter) = self.adapters.get(&device_id.namespace()) else { return Err(no_adapter_serves(device_id)) };
        capability_of::<dyn DeviceShellFrameRepairing, _>(adapter).ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This platform's device shell is not diagnosed or repaired by Trail.",
            )
            .detail("deviceId", device_id.as_str())
            .detail("capability", "deviceShellFrameRepair")
        })
    }

    /// Explicitly shows a device in the platform's simulator application. Never called
    /// implicitly.
    pub async fn present_device(&self, device_id: &DeviceId) -> TrailResult<DevicePresentationReceipt> {
        let Some(adapter) = self.adapters.get(&device_id.namespace()) else { return Err(no_adapter_serves(device_id)) };
        let Some(presenter) = capability_of::<dyn DevicePresentationProvider, _>(adapter) else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This device cannot be shown in a simulator application.",
            )
            .detail("deviceId", device_id.as_str()));
        };
        presenter.present_device(device_id).await
    }

    // MARK: - Use on demand

    /// Asks this daemon to use a physical device and keep using it (`DeviceUsageKeeper`): takes
    /// the device's ownership, opens its Session and holds it with a lease of the daemon's own
    /// until `release_device`, reopening it when it ends while the request stands. Returns once
    /// the use is `InUse` or `Failed`; the request outlives a failure and a deadline. Fails
    /// `device_in_use` when another Trail holds the device (the request is dropped),
    /// `device_not_ready` at the deadline (the request stays and keeps trying).
    pub async fn use_device(&self, device_id: &DeviceId, deadline: Duration) -> TrailResult<DeviceUsage> {
        if device_id.namespace().environment() != DeviceEnvironment::Physical {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Only a physical device is used on demand; a virtual device is turned on and off.",
            )
            .detail("reason", "physical_device_only")
            .detail("deviceId", device_id.as_str()));
        }
        if let Some(holder) = self.ownership.foreign_holder(device_id) {
            return Err(holder.in_use_error(device_id, None));
        }
        let target = self.slot(device_id)?;
        target.set_usage_requested(true);
        let keeper = self.usage_keeper();
        // Subscribed before the request: a change between the request and the first read is kept.
        let mut changes = self.usage_hub.stream();
        keeper.request(device_id);

        let deadline_at = monotonic_deadline(deadline, self.clock.now());
        let watched = keeper.clone();
        let watched_device = device_id.clone();
        let settled = with_runtime_deadline(deadline_at, self.clock.clone(), async move {
            if let Some(outcome) = watched.outcome(&watched_device) {
                return outcome;
            }
            while changes.next().await.is_some() {
                if let Some(outcome) = watched.outcome(&watched_device) {
                    return outcome;
                }
            }
            DeviceUsageOutcome::Withdrawn
        })
        .await;
        match settled {
            RuntimeDeadlineOutcome::TimedOut => Err(TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "Trail is still opening the device; it keeps trying.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str())
            .detail("reason", "use_pending")),
            RuntimeDeadlineOutcome::Completed(DeviceUsageOutcome::Rejected(error)) => Err(error),
            RuntimeDeadlineOutcome::Completed(DeviceUsageOutcome::Withdrawn) => Err(Self::use_stopped_error(device_id)),
            RuntimeDeadlineOutcome::Completed(DeviceUsageOutcome::InUse | DeviceUsageOutcome::Failed(_)) => {
                Ok(self.device_usage().remove(device_id).unwrap_or_else(DeviceUsage::free))
            }
        }
    }

    /// Ends the use of a device: the request goes, the keeper's lease closes and every other lease
    /// on the Session ends with `device_not_ready` (`reason=use_stopped`); nothing reopens it.
    /// Returns whether a request stood.
    pub async fn release_device(&self, device_id: &DeviceId) -> bool {
        // Only a use request is released: a device nobody asked to use (a virtual device, a phone
        // a client drives with directed commands) keeps its Session and its clients.
        if device_id.namespace().environment() != DeviceEnvironment::Physical {
            return false;
        }
        let Some(keeper) = self.usage_keeper_if_created() else { return false };
        if keeper.entry(device_id).is_none() {
            return false;
        }
        keeper.withdraw(device_id, true).await;
        if let Some(target) = self.existing_slot(device_id) {
            // A vacant slot has no Session to end; invalidating it would only record a failure.
            if target.usage_facts().phase != SessionUsagePhase::Vacant {
                target.invalidate(Self::use_stopped_error(device_id));
            }
            target.set_usage_requested(false);
        }
        true
    }

    /// The use axis of every device with a Session slot or a use request. A device in neither is
    /// free (`DeviceUsage::free`). Reads memory only: it never opens or wakes anything.
    pub fn device_usage(&self) -> HashMap<DeviceId, DeviceUsage> {
        let slots: Vec<(DeviceId, Arc<SessionSlot>)> =
            self.admission().slots.iter().map(|(device_id, slot)| (device_id.clone(), slot.clone())).collect();
        let entries = self.usage_keeper_if_created().map(|keeper| keeper.entries()).unwrap_or_default();
        let mut result: HashMap<DeviceId, DeviceUsage> = HashMap::new();
        for (device_id, slot) in slots {
            let usage = Self::usage(&device_id, slot.usage_facts(), entries.get(&device_id));
            result.insert(device_id, usage);
        }
        for (device_id, entry) in &entries {
            if !result.contains_key(device_id) {
                result.insert(device_id.clone(), Self::usage(device_id, SessionUsageFacts::VACANT, Some(entry)));
            }
        }
        result
    }

    /// The physical devices somebody asked to use, whatever became of it. One that a short command
    /// opened is not among them.
    pub fn devices_in_use(&self) -> HashSet<DeviceId> {
        self.usage_keeper_if_created().map(|keeper| keeper.entries().into_keys().collect()).unwrap_or_default()
    }

    /// A signal each time a use request or its state changed (`device_usage` answers what it is
    /// now). Ends when the Runtime shuts down.
    pub fn usage_changes(&self) -> EventStream<()> {
        self.usage_hub.stream()
    }

    /// A signal each time a directed command or a use request opened the Session of a physical
    /// device: what a passive reader was refused (`reason=not_in_use`) may answer now. A Session a
    /// passive reader itself brought back is not signaled, so a reading that fails never causes
    /// the next one. Ends when the Runtime shuts down.
    pub fn session_openings(&self) -> EventStream<()> {
        self.session_opening_hub.stream()
    }

    /// Tells the keeper a device may be reachable again (the device catalog or a holder changed),
    /// so a reconnecting device tries at once instead of at its next interval.
    pub fn note_device_availability(&self) {
        self.device_availability.notify();
    }

    fn usage(device_id: &DeviceId, facts: SessionUsageFacts, entry: Option<&DeviceUsageEntry>) -> DeviceUsage {
        if let Some(entry) = entry {
            let mut usage = DeviceUsage::new(entry.state, true);
            usage.active_operations = facts.finite_operations;
            usage.failure_code = entry.failure_code;
            usage.failure_reason = entry.failure_reason.clone();
            return usage;
        }
        // A virtual device is in use while a client holds a long lease; a physical one only on
        // request.
        let in_use = device_id.namespace().environment() != DeviceEnvironment::Physical && facts.has_client_lease;
        let mut usage = DeviceUsage::new(if in_use { DeviceUsageState::InUse } else { DeviceUsageState::Free }, false);
        usage.active_operations = facts.finite_operations;
        usage
    }

    fn use_stopped_error(device_id: &DeviceId) -> TrailError {
        TrailError::new(TrailErrorCode::DeviceNotReady, "The device was stopped in Trail.")
            .retryable(true)
            .detail("deviceId", device_id.as_str())
            .detail("reason", "use_stopped")
    }

    fn usage_keeper_if_created(&self) -> Option<Arc<DeviceUsageKeeper>> {
        self.usage_keeper.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }

    fn usage_keeper(&self) -> Arc<DeviceUsageKeeper> {
        let mut keeper = self.usage_keeper.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(existing) = keeper.as_ref() {
            return existing.clone();
        }
        let coordinator = self.me.clone();
        let generation_hub = self.generation_hub.clone();
        let power_adapters = self.adapters.clone();
        let transient_adapters = self.adapters.clone();
        let daemon_boot_id = self.daemon_boot_id.clone();
        let id_generator = self.id_generator.clone();
        let ended = self.me.clone();
        let host = DeviceUsageKeeperHost {
            open_session: Arc::new(move |device_id, owner, cancelled| {
                let coordinator = coordinator.clone();
                Box::pin(async move {
                    let Some(coordinator) = coordinator.upgrade() else {
                        return Err(TrailError::new(TrailErrorCode::DaemonUnavailable, "The Runtime is closed.")
                            .retryable(true));
                    };
                    // A slot made after a retirement (restart, cable out) starts without the
                    // request; the keeper's open marks it, so its vacancy keeps the ownership.
                    // Only while this keeper task stands: a withdrawal cancels it first.
                    coordinator.slot(&device_id)?.request_usage_for_keeper(&cancelled)?;
                    coordinator.open_session(&device_id, &owner).await
                })
            }),
            generations: Arc::new(move |device_id| generation_hub.stream(device_id)),
            live_power: Arc::new(move |device_id| {
                let adapter = power_adapters.get(&device_id.namespace()).cloned();
                Box::pin(async move {
                    match adapter {
                        Some(adapter) => adapter.live_power_state(&device_id).await,
                        None => None,
                    }
                })
            }),
            expects_transient_reconnect: Arc::new(move |device_id| {
                let adapter = transient_adapters.get(&device_id.namespace()).cloned();
                Box::pin(async move {
                    match adapter {
                        Some(adapter) => adapter.expects_transient_reconnect(&device_id).await,
                        None => false,
                    }
                })
            }),
            make_owner: Arc::new(move || {
                SessionOwnerRequest::new(
                    SessionClientKind::Daemon,
                    format!("daemon-{daemon_boot_id}"),
                    USE_OPERATION,
                    id_generator.make_id("correlation"),
                    None,
                )
            }),
            request_ended: Arc::new(move |device_id| {
                if let Some(target) = ended.upgrade().and_then(|coordinator| coordinator.existing_slot(device_id)) {
                    target.set_usage_requested(false);
                }
            }),
        };
        let created = DeviceUsageKeeper::new(
            host,
            self.clock.clone(),
            DeviceUsageKeeperTiming {
                reconnect_interval_nanoseconds: self.policy.usage_reconnect_interval_nanoseconds,
                reconnect_ceiling_nanoseconds: self.policy.usage_reconnect_ceiling_nanoseconds,
                stable_session_nanoseconds: self.policy.usage_stable_session_nanoseconds,
                give_up_nanoseconds: self.policy.usage_give_up_nanoseconds,
                random: None,
            },
            self.device_availability.clone(),
            self.usage_hub.clone(),
        );
        *keeper = Some(created.clone());
        created
    }

    // MARK: - Sessions

    /// Opens a lease. When the adapter proves the started device needs a restart
    /// (`DeviceRecovery`), the device is restarted once and the open is retried once.
    ///
    /// On a physical device nobody asked to use, an owner that only reads used devices
    /// (`SessionClientKindExt::opens_only_used_devices`) gets a lease on the Session already open,
    /// or `device_not_ready` (`reason=not_in_use`): nothing opens on its account.
    pub async fn open_session(&self, device_id: &DeviceId, owner: &SessionOwnerRequest) -> TrailResult<SessionHandle> {
        match self.open_session_once(device_id, owner).await {
            Err(error) if DeviceRecovery::requires_restart(&error) => {
                self.start_device(device_id, false).await?;
                self.open_session_once(device_id, owner).await
            }
            opened => opened,
        }
    }

    async fn open_session_once(&self, device_id: &DeviceId, owner: &SessionOwnerRequest) -> TrailResult<SessionHandle> {
        let slot = self.slot(device_id)?;
        let reservation = self.device_control.begin_opening(device_id, owner)?;
        // A lease the caller never receives is a failed open: it gives control back without
        // starting or renewing the agent's grace.
        let cancelled_open = reservation.clone().map(|reservation| {
            let control = self.device_control.clone();
            let device_id = device_id.clone();
            OnDrop::new(move || control.cancel_opening(&device_id, &reservation))
        });
        // Whoever opens a physical device on purpose (a directed command, the use request) tells
        // `session_openings` when it created the Session.
        let on_purpose = !owner.client_kind.opens_only_used_devices()
            || (owner.client_kind == SessionClientKind::Daemon && owner.operation == USE_OPERATION);
        let announces = on_purpose
            && device_id.namespace().environment() == DeviceEnvironment::Physical
            && slot.usage_facts().phase != SessionUsagePhase::Ready;
        let grant = match slot.open(owner).await {
            Ok(grant) => {
                if announces {
                    self.session_opening_hub.notify();
                }
                grant
            }
            Err(error) => {
                drop(cancelled_open);
                return Err(error);
            }
        };
        if let Some(cancelled_open) = cancelled_open {
            cancelled_open.disarm();
        }
        let on_close = reservation.map(|reservation| {
            self.device_control.bind_lease(device_id, &reservation, &grant.identity.lease_id);
            let control = self.device_control.clone();
            let device_id = device_id.clone();
            let lease_id = grant.identity.lease_id.clone();
            Box::new(move || control.lease_released(&device_id, &lease_id)) as Box<dyn FnOnce() + Send>
        });
        Ok(SessionHandle::new(slot, grant, on_close))
    }

    /// Runs one finite operation on the device's Session, opening it when needed.
    ///
    /// A `Read` that fails because the Session's Runner was lost under it (killed, uninstalled or
    /// replaced from outside), and whose failure retired the generation, runs once more on the
    /// next generation, which installs and starts the Runner again: a read never changed the
    /// device, so repeating it is safe. A `Change` is never repeated: it may have reached the
    /// device, and its caller hears the failure (`action_outcome_unknown` when the outcome is
    /// unknown); the next operation opens the next generation.
    pub async fn with_session<T, F, Fut>(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        kind: SessionOperationKind,
        operation: F,
    ) -> TrailResult<T>
    where
        F: Fn(DeviceSessionAccess) -> Fut,
        Fut: Future<Output = TrailResult<T>>,
    {
        let failure = match self.run_finite_operation(device_id, owner, &operation).await {
            Ok(Ok(value)) => return Ok(value),
            Ok(Err(failure)) => failure,
            Err(error) => return Err(error),
        };
        if kind != SessionOperationKind::Read
            || !failure.generation_ended
            || !new_generation_may_recover(&failure.error)
        {
            return Err(failure.error);
        }
        LOG.notice(
            "Read runs again after its Runner was lost",
            &[("device", LogValue::public(device_id.clone())), ("error.code", LogValue::public(failure.error.code))],
        );
        match self.run_finite_operation(device_id, owner, &operation).await {
            Ok(Ok(value)) => Ok(value),
            Ok(Err(again)) => Err(again.error),
            Err(error) => Err(error),
        }
    }

    /// One finite operation on one lease. An error from the operation comes back as
    /// `FiniteOperationFailure`, saying whether it ended the generation; an error opening the
    /// Session comes back as is.
    async fn run_finite_operation<T, F, Fut>(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        operation: &F,
    ) -> TrailResult<Result<T, FiniteOperationFailure>>
    where
        F: Fn(DeviceSessionAccess) -> Fut,
        Fut: Future<Output = TrailResult<T>>,
    {
        let handle = self.open_session(device_id, owner).await?;
        // One finite operation: a route move to a better transport waits for it instead of
        // cutting it.
        handle.mark_finite_operation();
        match operation(handle.access().clone()).await {
            Ok(value) => {
                handle.close();
                Ok(Ok(value))
            }
            Err(error) => {
                let generation_ended = handle.generation_ended();
                handle.close();
                Ok(Err(FiniteOperationFailure { error, generation_ended }))
            }
        }
    }

    pub fn session_snapshots(&self) -> Vec<SessionSnapshot> {
        let slots: Vec<Arc<SessionSlot>> = self.admission().slots.values().cloned().collect();
        let mut snapshots: Vec<SessionSnapshot> = slots.iter().filter_map(|slot| slot.snapshot()).collect();
        snapshots.sort_by(|lhs, rhs| lhs.device_id.cmp(&rhs.device_id).then(lhs.generation.cmp(&rhs.generation)));
        snapshots
    }

    /// The screen reader of every device with a ready Session, read through each platform's cheap
    /// observation. Devices without a Session, without a reader or whose read failed are absent:
    /// the list never wakes a device to ask.
    pub async fn screen_reader_states(&self) -> HashMap<DeviceId, ScreenReaderState> {
        let slots: Vec<(DeviceId, Arc<SessionSlot>)> =
            self.admission().slots.iter().map(|(device_id, slot)| (device_id.clone(), slot.clone())).collect();
        let mut reads = JoinSet::new();
        for (device_id, slot) in slots {
            reads.spawn(async move { (device_id, slot.observed_screen_reader_state().await) });
        }
        let mut states = HashMap::new();
        while let Some(read) = reads.join_next().await {
            match read {
                Ok((device_id, Some(state))) => {
                    states.insert(device_id, state);
                }
                Ok((_, None)) => {}
                Err(failure) if failure.is_panic() => std::panic::resume_unwind(failure.into_panic()),
                Err(_) => {}
            }
        }
        states
    }

    pub fn invalidate_session(&self, device_id: &DeviceId, reason: TrailError) {
        if let Some(slot) = self.existing_slot(device_id) {
            slot.invalidate(reason);
        }
    }

    /// Ends the Session of every device that stopped outside Trail (Device Hub, `simctl`), so
    /// nothing it owns — a Runner host above all — boots the device again. Returns those devices.
    pub async fn retire_sessions_of_stopped_devices(&self) -> Vec<DeviceId> {
        let slots: Vec<(DeviceId, Arc<SessionSlot>)> = {
            let state = self.admission();
            state
                .slots
                .iter()
                .filter(|(device_id, _)| !state.device_transitions.contains(*device_id))
                .map(|(device_id, slot)| (device_id.clone(), slot.clone()))
                .collect()
        };
        let mut retired = Vec::new();
        for (device_id, slot) in slots {
            // A device this daemon keeps without a Session (ownership outlives it) goes with the
            // device.
            if slot.holds_ownership_while_vacant() {
                if let Some(adapter) = self.adapters.get(&device_id.namespace())
                    && let Some(power) = adapter.live_power_state(&device_id).await
                    && power != DeviceObservedState::Started
                {
                    slot.release_ownership_of_stopped_device();
                }
                continue;
            }
            let Some(snapshot) = slot.snapshot() else { continue };
            if snapshot.state != SessionLifecycleState::Ready && snapshot.state != SessionLifecycleState::Creating {
                continue;
            }
            let Some(adapter) = self.adapters.get(&device_id.namespace()) else { continue };
            let Some(power) = adapter.live_power_state(&device_id).await else { continue };
            if power == DeviceObservedState::Started {
                // Always cable priority: a Session never changes route by itself, so one opened
                // over Wi‑Fi is retired when the cable of the same boot is usable; the next lease
                // opens on USB. The slot waits for a running action instead of cutting it.
                if snapshot.state == SessionLifecycleState::Ready
                    && adapter.live_preferred_route_available(&device_id).await
                {
                    LOG.notice(
                        "Session moves to the preferred route",
                        &[("device", LogValue::public(device_id.clone()))],
                    );
                    slot.retire_for_preferred_route(
                        TrailError::new(
                            TrailErrorCode::DeviceChanged,
                            "The device's USB cable is connected; Trail moves its Session to the cable.",
                        )
                        .retryable(true)
                        .detail("deviceId", device_id.as_str())
                        .detail("reason", "preferred_route"),
                    );
                }
                continue;
            }
            // A physical device is never stopped: unavailable is its generation's transport gone,
            // or the device still connected but no longer usable.
            //
            // The first mirror of an iPhone/iPad that only mirrors over the cable makes it switch
            // USB configuration and drop off the bus for a moment. While the adapter expects that,
            // the drop is not the device going away: the Session stays and its own streams end the
            // Session if the device is really gone; the long watch interval re-checks once the
            // window closes.
            let physical = device_id.namespace().environment() == DeviceEnvironment::Physical;
            if physical
                && power == DeviceObservedState::Unavailable
                && adapter.expects_transient_reconnect(&device_id).await
            {
                LOG.debug(
                    "Power watch keeps the Session through an expected USB reconfiguration",
                    &[("device", LogValue::public(device_id.clone()))],
                );
                continue;
            }
            let reason = if physical && power == DeviceObservedState::Unavailable {
                let diagnostic = adapter.live_unavailability(&device_id).await;
                TrailError::physical_device_unavailable(&device_id, diagnostic.as_ref())
            } else {
                TrailError::new(TrailErrorCode::DeviceNotReady, "The device stopped outside Trail.")
                    .retryable(true)
                    .detail("deviceId", device_id.as_str())
                    .detail("observedState", power.as_str())
            };
            slot.invalidate(reason);
            self.device_control.device_stopped(&device_id);
            retired.push(device_id);
        }
        retired
    }

    /// Starts the power watch: `retire_sessions_of_stopped_devices` on every element of `changes`
    /// (the device catalog changed: the caller yields a signal) and, as a safety net for a change
    /// no signal reported, on the policy's long interval, until shutdown. On that interval it also
    /// lets go of the physical devices nobody uses. Idempotent.
    pub fn start_power_watch(&self, mut changes: EventStream<()>) {
        let mut state = self.admission();
        if state.power_watch.is_some() || state.phase != AdmissionPhase::Accepting {
            return;
        }
        let interval = Duration::from_nanos(self.policy.device_power_watch_interval_nanoseconds);
        let clock = self.clock.clone();
        let on_change = self.me.clone();
        let on_interval = self.me.clone();
        state.power_watch = Some(OwnedTask::spawn(async move {
            let changed = async move {
                while changes.next().await.is_some() {
                    let Some(coordinator) = on_change.upgrade() else { return };
                    coordinator.retire_sessions_of_stopped_devices().await;
                }
            };
            let ticking = async move {
                loop {
                    clock.sleep_for(interval).await;
                    let Some(coordinator) = on_interval.upgrade() else { return };
                    coordinator.retire_sessions_of_stopped_devices().await;
                    coordinator.retire_idle_sessions_of_physical_devices();
                }
            };
            tokio::join!(changed, ticking);
        }));
    }

    /// The Session generations of `device_id` for a passive companion: the live generation, if
    /// any, as `Ready` on subscribe, then `Ready` for each new generation and `Ending` before the
    /// teardown of each. Subscribing creates nothing and keeps nothing alive: no Session is opened
    /// or extended, idle retirement ignores the companion, and a failure through its access never
    /// retires the generation. The stream ends when the Runtime shuts down.
    pub fn session_generations(&self, device_id: &DeviceId) -> EventStream<SessionGenerationEvent> {
        self.generation_hub.stream(device_id)
    }

    /// Ends every Session no client has used for the policy's idle time.
    pub fn retire_idle_sessions(&self) {
        self.retire_idle_sessions_where(|_| true);
    }

    /// The same for the devices in somebody's hands. A Simulator or an emulator is there for Trail,
    /// and keeping it ready costs its user nothing.
    fn retire_idle_sessions_of_physical_devices(&self) {
        self.retire_idle_sessions_where(|device_id| device_id.namespace().environment() == DeviceEnvironment::Physical);
    }

    fn retire_idle_sessions_where(&self, includes: impl Fn(&DeviceId) -> bool) {
        let slots: Vec<Arc<SessionSlot>> = {
            let state = self.admission();
            state.slots.iter().filter(|(device_id, _)| includes(device_id)).map(|(_, slot)| slot.clone()).collect()
        };
        let now = self.clock.now();
        for slot in slots {
            slot.retire_if_idle(now);
        }
    }

    pub async fn shutdown(&self) -> RuntimeShutdownReport {
        let mut finished = {
            let mut state = self.admission();
            match &state.shutdown {
                Some(existing) => existing.clone(),
                None => {
                    state.phase = AdmissionPhase::Draining;
                    self.ownership.stop_watching();
                    state.power_watch = None;
                    let slots: Vec<Arc<SessionSlot>> = state.slots.values().cloned().collect();
                    let adapters: Vec<Arc<dyn SessionAdapter>> = self.adapters.values().cloned().collect();
                    let keeper = self.usage_keeper_if_created();
                    let policy = self.policy;
                    let clock = self.clock.clone();
                    let (sender, receiver) = watch::channel(None);
                    tokio::spawn(async move {
                        // The keeper's leases close first; admission is draining, so nothing
                        // reopens them.
                        if let Some(keeper) = keeper {
                            keeper.stop_all().await;
                        }
                        let report = Self::perform_shutdown(slots, adapters, policy, clock).await;
                        // Every waiter reads it; none may be left.
                        let _ = sender.send(Some(report));
                    });
                    state.shutdown = Some(receiver.clone());
                    receiver
                }
            }
        };
        let report = match finished.wait_for(Option::is_some).await {
            Ok(report) => report.clone().unwrap_or_else(|| RuntimeShutdownReport { cleanup_failures: Vec::new() }),
            // The shutdown task ended without a report: it panicked, which already failed loudly.
            Err(_) => RuntimeShutdownReport { cleanup_failures: Vec::new() },
        };
        self.device_control.stop();
        self.generation_hub.finish();
        self.usage_hub.finish();
        self.session_opening_hub.finish();
        self.admission().phase = AdmissionPhase::Closed;
        report
    }

    /// The same target used by the operation, for crash attribution before it takes its lease.
    pub fn selected_application_id(&self, device_id: &DeviceId, owner: &SessionOwnerRequest) -> Option<String> {
        self.existing_slot(device_id)?.selected_application_id_for_owner(owner)
    }

    pub(crate) fn slot(&self, device_id: &DeviceId) -> TrailResult<Arc<SessionSlot>> {
        let mut state = self.admission();
        if state.phase != AdmissionPhase::Accepting {
            return Err(draining_or_closed());
        }
        if state.device_transitions.contains(device_id) {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "The device is transitioning and cannot admit a new Session.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str()));
        }
        if let Some(existing) = state.slots.get(device_id) {
            return Ok(existing.clone());
        }
        let Some(adapter) = self.adapters.get(&device_id.namespace()) else {
            return Err(no_adapter_for_namespace(device_id));
        };
        let slot = self.make_slot(device_id, adapter.clone());
        state.slots.insert(device_id.clone(), slot.clone());
        Ok(slot)
    }

    fn make_slot(&self, device_id: &DeviceId, adapter: Arc<dyn SessionAdapter>) -> Arc<SessionSlot> {
        let hub = self.usage_hub.clone();
        SessionSlot::new(SessionSlotConfiguration {
            device_id: device_id.clone(),
            daemon_boot_id: self.daemon_boot_id.clone(),
            adapter,
            policy: self.policy,
            clock: self.clock.clone(),
            id_generator: self.id_generator.clone(),
            lifecycle_sink: self.lifecycle_sink.clone(),
            lease_change_sink: self.lease_change_sink.clone(),
            ownership_registry: self.ownership.clone(),
            restore_ledger: self.restore_ledger.clone(),
            generation_hub: self.generation_hub.clone(),
            usage_changed: Arc::new(move || hub.notify()),
        })
    }

    /// Marks the device as in a lifecycle transition and returns
    /// its adapter, with its slot taken out of the table when `remove_slot`.
    fn begin_device_transition(&self, device_id: &DeviceId, remove_slot: bool) -> TrailResult<AdmittedTransition> {
        let mut state = self.admission();
        if state.phase != AdmissionPhase::Accepting {
            return Err(draining_or_closed());
        }
        if state.device_transitions.contains(device_id) {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "The device already has a lifecycle transition in progress.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str()));
        }
        let Some(adapter) = self.adapters.get(&device_id.namespace()).cloned() else {
            return Err(no_adapter_for_namespace(device_id));
        };
        state.device_transitions.insert(device_id.clone());
        let slot = if remove_slot { state.slots.remove(device_id) } else { None };
        Ok((adapter, slot))
    }

    /// Ends the device's transition when the returned guard goes, however the operation ends.
    fn end_device_transition_on_drop(&self, device_id: &DeviceId) -> OnDrop<impl FnOnce()> {
        let coordinator = self.me.clone();
        let device_id = device_id.clone();
        OnDrop::new(move || {
            if let Some(coordinator) = coordinator.upgrade() {
                coordinator.admission().device_transitions.remove(&device_id);
            }
        })
    }

    async fn perform_shutdown(
        slots: Vec<Arc<SessionSlot>>,
        adapters: Vec<Arc<dyn SessionAdapter>>,
        policy: RuntimePolicy,
        clock: SharedClock,
    ) -> RuntimeShutdownReport {
        // Before any teardown, while every connection still answers.
        let mut preparing = JoinSet::new();
        for slot in &slots {
            let slot = slot.clone();
            preparing.spawn(async move { slot.prepare_for_runtime_shutdown().await });
        }
        join_all(&mut preparing).await;

        let mut shutting_down = JoinSet::new();
        for slot in &slots {
            let slot = slot.clone();
            shutting_down.spawn(async move {
                slot.shutdown(
                    TrailError::new(TrailErrorCode::DaemonUnavailable, "The daemon is shutting down."),
                    RuntimeLifecycleTerminalReason::DaemonShutdown,
                )
                .await
            });
        }
        let mut failures: Vec<CleanupFailure> = join_all(&mut shutting_down).await.into_iter().flatten().collect();

        let mut adapter_shutdowns = JoinSet::new();
        for adapter in adapters {
            let clock = clock.clone();
            adapter_shutdowns.spawn(async move {
                let deadline = runtime_deadline(policy.shutdown_slot_teardown_nanoseconds, clock.as_ref());
                let namespace = adapter.namespace();
                match deadline_unless_cancelled(deadline, &clock, None, async move { adapter.shutdown_adapter().await })
                    .await
                {
                    RuntimeDeadlineOutcome::Completed(failures) => failures,
                    RuntimeDeadlineOutcome::TimedOut => vec![CleanupFailure::new(
                        format!("adapter:{}", namespace.as_str()),
                        TrailErrorCode::Timeout,
                        "Adapter shutdown exceeded its deadline.",
                    )],
                }
            });
        }
        failures.extend(join_all(&mut adapter_shutdowns).await.into_iter().flatten());
        failures.sort_by(|lhs, rhs| {
            (lhs.resource.as_str(), lhs.code.as_str(), lhs.message.as_str()).cmp(&(
                rhs.resource.as_str(),
                rhs.code.as_str(),
                rhs.message.as_str(),
            ))
        });
        RuntimeShutdownReport { cleanup_failures: failures }
    }
}

/// Every result of `set`, in completion order. A panicked task fails the shutdown loudly.
async fn join_all<T: Send + 'static>(set: &mut JoinSet<T>) -> Vec<T> {
    let mut results = Vec::new();
    while let Some(joined) = set.join_next().await {
        match joined {
            Ok(value) => results.push(value),
            Err(failure) if failure.is_panic() => std::panic::resume_unwind(failure.into_panic()),
            Err(_) => {}
        }
    }
    results
}
