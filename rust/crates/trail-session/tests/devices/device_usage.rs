//! Device use: the daemon keeps the Session of a device the user asked to use.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::FutureExt;
use trail_base::{Capabilities, DeviceId, DeviceNamespace, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceDiscoveryProvider, DeviceObservedState, DeviceRestartResult,
    DeviceStartResult, DeviceStopResult, DeviceTransport, HostPlatformConfiguration, HostReadinessProbe,
    HostToolchainEvidence, PhysicalDeviceConnection, SafeDiagnostic,
};
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, DeviceUsage, DeviceUsageState, GenerationToken, SessionClientKind,
    SessionLifecycleState, SessionOperationKind, SessionOwnerRequest, SessionSetupFailure, SessionTeardownReport,
};
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage, FakeStageFault};
use trail_session::{
    RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy, SessionAdapter, SessionHandle,
};

use crate::devices::ownership_registry::RecordingOwnershipRegistry;
use crate::devices::support::owner;
use crate::devices::waiting::{eventually, settle};

const SECOND: u64 = 1_000_000_000;

fn make_physical() -> DeviceDescriptor {
    let id = DeviceId::new(DeviceNamespace::IosDevice, "usage-iphone").unwrap();
    let mut init = DeviceDescriptorInit::new(id, "usage-iphone", "iOS 27.1", DeviceObservedState::Started, 1);
    init.boot_identity = Some("boot-usage-iphone".to_owned());
    init.physical_connection = Some(
        PhysicalDeviceConnection::new([DeviceTransport::Usb], DeviceTransport::Usb, "iPhone18,1", None, None).unwrap(),
    );
    DeviceDescriptor::new(init).unwrap()
}

fn make_simulator() -> DeviceDescriptor {
    let id = DeviceId::new(DeviceNamespace::IosSimulator, "usage-sim").unwrap();
    let mut init = DeviceDescriptorInit::new(id, "usage-sim", "iOS 27.0", DeviceObservedState::Started, 1);
    init.boot_identity = Some("boot-usage-sim".to_owned());
    DeviceDescriptor::new(init).unwrap()
}

fn cli_owner(operation: &str) -> SessionOwnerRequest {
    owner(SessionClientKind::Cli, "usage-tests", operation, &format!("correlation-{operation}"))
}

fn physical_adapter(device: DeviceDescriptor) -> FakeSessionAdapter {
    FakeSessionAdapter::with_fixtures("fake-ios-device", DeviceNamespace::IosDevice, vec![device], None, None, None)
}

fn runtime_over(
    daemon_boot_id: &str,
    adapter: Arc<dyn SessionAdapter>,
    clock: Arc<FakeRuntimeClock>,
    registry: Arc<RecordingOwnershipRegistry>,
) -> Arc<RuntimeCoordinator> {
    let mut configuration = RuntimeCoordinatorConfiguration::new(daemon_boot_id, vec![adapter]);
    configuration.policy = RuntimePolicy { idle_retention_nanoseconds: 10, ..RuntimePolicy::DEFAULT };
    configuration.clock = clock as SharedClock;
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    configuration.ownership = registry;
    RuntimeCoordinator::new(configuration).unwrap()
}

struct Fixture {
    adapter: Arc<FakeSessionAdapter>,
    clock: Arc<FakeRuntimeClock>,
    registry: Arc<RecordingOwnershipRegistry>,
    runtime: Arc<RuntimeCoordinator>,
    device_id: DeviceId,
}

impl Fixture {
    fn new() -> Self {
        let device = make_physical();
        let device_id = device.device_id.clone();
        let adapter = Arc::new(physical_adapter(device));
        let clock = Arc::new(FakeRuntimeClock::new(0));
        let registry = RecordingOwnershipRegistry::new();
        let runtime = runtime_over("daemon-usage", adapter.clone(), clock.clone(), registry.clone());
        Self { adapter, clock, registry, runtime, device_id }
    }

    fn owns(&self) -> bool {
        self.registry.owns(&self.device_id)
    }

    async fn try_use(&self) -> TrailResult<DeviceUsage> {
        self.runtime.use_device(&self.device_id, Duration::from_secs(30)).await
    }

    async fn use_it(&self) -> DeviceUsage {
        self.try_use().await.unwrap()
    }

    fn usage(&self) -> Option<DeviceUsage> {
        self.runtime.device_usage().remove(&self.device_id)
    }

    fn state(&self) -> Option<DeviceUsageState> {
        self.usage().map(|usage| usage.state)
    }

    fn requested(&self) -> Option<bool> {
        self.usage().map(|usage| usage.requested)
    }

    fn lose_session(&self, message: &str) {
        self.runtime.invalidate_session(
            &self.device_id,
            TrailError::new(TrailErrorCode::DeviceChanged, message).retryable(true),
        );
    }

    async fn wait_for_no_session(&self) {
        eventually(async || self.runtime.session_snapshots().is_empty()).await;
    }
}

#[tokio::test]
async fn use_takes_ownership_opens_the_session_and_reports_the_device_in_use() {
    let fixture = Fixture::new();

    let usage = fixture.use_it().await;

    assert_eq!(usage.state, DeviceUsageState::InUse);
    assert!(usage.requested);
    assert!(fixture.owns());
    assert_eq!(fixture.adapter.active_session_count(), 1);
    let snapshot = fixture.runtime.session_snapshots().into_iter().next().unwrap();
    assert_eq!(snapshot.state, SessionLifecycleState::Ready);
    // The keeper's lease is the daemon's own: it never counts as a client.
    let kinds: Vec<_> = snapshot.owners.iter().map(|owner| owner.client_kind).collect();
    assert_eq!(kinds, [SessionClientKind::Daemon]);
    let operations: Vec<_> = snapshot.owners.iter().map(|owner| owner.operation.as_str()).collect();
    assert_eq!(operations, ["device.use"]);
    fixture.runtime.shutdown().await;
    assert!(!fixture.owns());
}

#[tokio::test]
async fn the_device_stays_in_use_after_the_client_that_asked_for_it_is_gone() {
    let fixture = Fixture::new();
    fixture.use_it().await;

    let handle = fixture.runtime.open_session(&fixture.device_id, &cli_owner("cli")).await.unwrap();
    handle.close();
    fixture.clock.advance_by(10);
    fixture.runtime.retire_idle_sessions();
    settle().await;

    assert_eq!(fixture.state(), Some(DeviceUsageState::InUse));
    assert_eq!(fixture.adapter.active_session_count(), 1);
    assert!(fixture.owns());
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn release_ends_the_session_gives_the_ownership_back_and_leaves_nothing_running() {
    let fixture = Fixture::new();
    fixture.use_it().await;
    let handle = fixture.runtime.open_session(&fixture.device_id, &cli_owner("agent")).await.unwrap();

    assert!(fixture.runtime.release_device(&fixture.device_id).await);

    eventually(async || fixture.adapter.active_session_count() == 0).await;
    eventually(async || !fixture.owns()).await;
    assert_eq!(fixture.requested(), Some(false));
    assert_eq!(fixture.state(), Some(DeviceUsageState::Free));
    // The agent's lease ended with an explicit reason, not a silent hang.
    handle.access().ping().await.unwrap_err();
    handle.close();
    // Nothing reopens it.
    fixture.runtime.note_device_availability();
    settle().await;
    assert_eq!(fixture.adapter.create_count(), 1);
    assert!(!fixture.runtime.release_device(&fixture.device_id).await);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn release_without_a_request_touches_nothing_the_clients_driving_the_device_keep_their_session() {
    let fixture = Fixture::new();
    let handle = fixture.runtime.open_session(&fixture.device_id, &cli_owner("cli")).await.unwrap();

    assert!(!fixture.runtime.release_device(&fixture.device_id).await);

    handle.access().ping().await.unwrap();
    assert_eq!(fixture.adapter.active_session_count(), 1);
    handle.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_finite_command_with_no_request_opens_and_lets_go_when_the_session_idles_out() {
    let fixture = Fixture::new();

    let during = fixture
        .runtime
        .with_session(&fixture.device_id, &cli_owner("screenshot"), SessionOperationKind::Change, |_| async {
            Ok(fixture.usage())
        })
        .await
        .unwrap()
        .unwrap();

    // The command is counted, but a short command never shows the device as in use.
    assert_eq!(during.state, DeviceUsageState::Free);
    assert_eq!(during.active_operations, 1);
    assert!(!during.requested);
    assert!(fixture.owns());

    fixture.clock.advance_by(10);
    fixture.runtime.retire_idle_sessions();
    fixture.wait_for_no_session().await;

    assert!(!fixture.owns());
    assert_eq!(fixture.state(), Some(DeviceUsageState::Free));
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_session_lost_while_the_use_stands_reconnects_when_the_device_is_back() {
    let fixture = Fixture::new();
    fixture.use_it().await;

    fixture.adapter.set_live_power_state(Some(DeviceObservedState::Unavailable), &fixture.device_id);
    fixture.lose_session("The cable came out.");
    eventually(async || fixture.state() == Some(DeviceUsageState::Reconnecting)).await;
    // The request keeps the ownership while the device is away.
    assert_eq!(fixture.requested(), Some(true));
    assert!(fixture.owns());
    assert_eq!(fixture.adapter.create_count(), 1);
    settle().await;

    // Away for longer than the reconnection delay: back, it tries at once.
    fixture.clock.advance_by(6 * SECOND);
    fixture.adapter.set_live_power_state(Some(DeviceObservedState::Started), &fixture.device_id);
    fixture.runtime.note_device_availability();

    eventually(async || fixture.state() == Some(DeviceUsageState::InUse)).await;
    assert_eq!(fixture.adapter.create_count(), 2);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn an_unplugged_device_in_use_keeps_its_ownership_through_the_stopped_device_watch() {
    let fixture = Fixture::new();
    fixture.use_it().await;

    fixture.adapter.set_live_power_state(Some(DeviceObservedState::Unavailable), &fixture.device_id);
    fixture.lose_session("The cable came out.");
    eventually(async || fixture.state() == Some(DeviceUsageState::Reconnecting)).await;
    fixture.wait_for_no_session().await;

    // Unplugged is not stopped: the power watch that lets go of a stopped device leaves a used one
    // held.
    fixture.runtime.retire_sessions_of_stopped_devices().await;
    assert!(fixture.owns());
    assert_eq!(fixture.requested(), Some(true));

    // Released by the user, the device goes.
    fixture.runtime.release_device(&fixture.device_id).await;
    assert!(!fixture.owns());
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_device_in_use_restarts_without_waiting_for_the_use_and_comes_back_in_use() {
    let fixture = Fixture::new();
    fixture.use_it().await;

    // The clock stands still: a wait for the use to let go by itself would never end.
    let restart = fixture.runtime.restart_device(&fixture.device_id);
    tokio::time::timeout(Duration::from_secs(5), restart).await.expect("restarted").unwrap();

    assert_eq!(fixture.requested(), Some(true));
    fixture.clock.advance_by(6 * SECOND);
    eventually(async || fixture.state() == Some(DeviceUsageState::InUse)).await;
    assert_eq!(fixture.adapter.create_count(), 2);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_teardown_failure_the_recovery_settled_does_not_refuse_a_later_restart() {
    let fixture = Fixture::new();
    fixture.use_it().await;
    fixture.adapter.set_fault(
        Some(FakeStageFault::unproven(TrailError::new(TrailErrorCode::HostTransportUnavailable, "Out of reach."))),
        FakeSessionStage::Shutdown,
    );
    fixture.lose_session("The network route was dropped.");
    eventually(async || fixture.state() == Some(DeviceUsageState::Reconnecting)).await;
    settle().await;
    fixture.adapter.set_fault(None, FakeSessionStage::Shutdown);
    eventually(async || {
        fixture.clock.advance_by(6 * SECOND);
        fixture.state() == Some(DeviceUsageState::InUse)
    })
    .await;
    assert_eq!(fixture.adapter.create_count(), 2);

    let restart = fixture.runtime.restart_device(&fixture.device_id);
    tokio::time::timeout(Duration::from_secs(5), restart).await.expect("restarted").unwrap();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn without_a_request_nothing_reopens_a_lost_session() {
    let fixture = Fixture::new();
    let handle = fixture.runtime.open_session(&fixture.device_id, &cli_owner("cli")).await.unwrap();
    fixture.lose_session("The cable came out.");
    handle.close();
    fixture.wait_for_no_session().await;

    fixture.runtime.note_device_availability();
    settle().await;

    assert_eq!(fixture.adapter.create_count(), 1);
    assert_eq!(fixture.state(), Some(DeviceUsageState::Free));
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn take_over_by_another_trail_erases_the_request_the_loser_does_not_reopen() {
    let fixture = Fixture::new();
    fixture.runtime.start_ownership_watch();
    fixture.use_it().await;

    fixture.registry.ask(&fixture.device_id).await;

    eventually(async || !fixture.owns()).await;
    fixture.wait_for_no_session().await;
    assert_ne!(fixture.requested(), Some(true));
    // The other Trail let go again; the device is reachable, and still nothing reopens.
    fixture.registry.withdraw(&fixture.device_id);
    fixture.runtime.note_device_availability();
    settle().await;
    assert_eq!(fixture.adapter.create_count(), 1);
    assert!(!fixture.owns());
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_device_held_by_another_trail_is_refused_with_its_holder_and_keeps_no_request() {
    let fixture = Fixture::new();
    fixture.registry.set_foreign_holder(&fixture.device_id);

    let error = fixture.try_use().await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceInUse);
    assert_ne!(fixture.requested(), Some(true));
    assert_eq!(fixture.adapter.create_count(), 0);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_failure_retrying_cannot_fix_stops_at_failed_and_keeps_the_request_trying_again_can_recover() {
    let fixture = Fixture::new();
    fixture.adapter.set_fault(
        Some(FakeStageFault::new(TrailError::new(TrailErrorCode::RunnerIncompatible, "The Runner does not fit."))),
        FakeSessionStage::Create,
    );

    let failed = fixture.use_it().await;

    assert_eq!(failed.state, DeviceUsageState::Failed);
    assert!(failed.requested);
    assert!(failed.failure_code.is_some());
    // Nothing keeps trying on its own.
    fixture.runtime.note_device_availability();
    settle().await;
    assert_eq!(fixture.state(), Some(DeviceUsageState::Failed));

    fixture.adapter.set_fault(None, FakeSessionStage::Create);
    let recovered = fixture.use_it().await;
    assert_eq!(recovered.state, DeviceUsageState::InUse);
    assert_eq!(recovered.failure_code, None);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_definite_failure_that_names_its_reason_carries_it_to_the_use_axis_at_once() {
    let fixture = Fixture::new();
    fixture.adapter.set_fault(
        Some(FakeStageFault::new(
            TrailError::new(TrailErrorCode::RunnerUnavailable, "The Runner does not start.")
                .retryable(false)
                .detail("reason", "runner_not_starting"),
        )),
        FakeSessionStage::Create,
    );

    let failed = fixture.use_it().await;

    assert_eq!(failed.state, DeviceUsageState::Failed);
    assert_eq!(failed.failure_code, Some(TrailErrorCode::RunnerUnavailable));
    assert_eq!(failed.failure_reason.as_deref(), Some("runner_not_starting"));

    fixture.adapter.set_fault(None, FakeSessionStage::Create);
    let recovered = fixture.use_it().await;
    assert_eq!(recovered.failure_reason, None);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_failure_retrying_can_fix_keeps_opening_and_gets_there_when_the_device_answers() {
    let fixture = Fixture::new();
    fixture.adapter.set_fault(
        Some(FakeStageFault::new(TrailError::new(TrailErrorCode::DeviceNotReady, "Locked.").retryable(true))),
        FakeSessionStage::Create,
    );
    let waiting = {
        let (runtime, device_id) = (fixture.runtime.clone(), fixture.device_id.clone());
        tokio::spawn(async move { runtime.use_device(&device_id, Duration::from_secs(30)).await })
    };

    eventually(async || fixture.adapter.create_count() >= 1).await;
    eventually(async || fixture.state() == Some(DeviceUsageState::Opening)).await;
    assert_eq!(fixture.requested(), Some(true));
    // The request keeps the hold between tries: letting go would signal a holder change per try
    // (each one waking the next at once) and leave a gap for another Trail to take the device.
    eventually(async || fixture.adapter.create_count() >= 1 && fixture.owns()).await;
    settle().await;
    let tries = fixture.adapter.create_count();
    settle().await;
    assert!(fixture.owns());
    assert_eq!(fixture.adapter.create_count(), tries, "a failed try waits for its backoff delay");

    // A signal with the device still there does not cut the backoff wait: the next try waits
    // for its deadline (the Session clock, a few seconds at most for the first delay).
    fixture.runtime.note_device_availability();
    settle().await;
    assert_eq!(fixture.adapter.create_count(), tries);

    fixture.adapter.set_fault(None, FakeSessionStage::Create);
    eventually(async || {
        fixture.clock.advance_by(5 * SECOND);
        settle().await;
        fixture.adapter.create_count() > tries
    })
    .await;

    let usage = waiting.await.unwrap().unwrap();
    assert_eq!(usage.state, DeviceUsageState::InUse);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_virtual_device_is_not_used_on_demand_its_use_is_a_clients_long_lease() {
    let simulator = make_simulator();
    let device_id = simulator.device_id.clone();
    let adapter = Arc::new(FakeSessionAdapter::new(vec![simulator]));
    let registry = RecordingOwnershipRegistry::new();
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let runtime = runtime_over("daemon-usage-virtual", adapter, clock.clone(), registry.clone());

    let refused = runtime.use_device(&device_id, Duration::from_secs(1)).await.unwrap_err();
    assert_eq!(refused.code, TrailErrorCode::InvalidArgument);
    assert_eq!(refused.detail_value("reason"), Some("physical_device_only"));

    let handle = runtime.open_session(&device_id, &cli_owner("desktop-mirror")).await.unwrap();
    let held = runtime.device_usage().remove(&device_id).unwrap();
    assert_eq!(held.state, DeviceUsageState::InUse);
    assert!(!held.requested);
    handle.close();
    assert_eq!(runtime.device_usage().remove(&device_id).map(|usage| usage.state), Some(DeviceUsageState::Free));

    // Sticky: the ownership outlives the Session, request or not.
    clock.advance_by(10);
    runtime.retire_idle_sessions();
    eventually(async || runtime.session_snapshots().is_empty()).await;
    assert!(registry.owns(&device_id));
    runtime.shutdown().await;
}

// Passive owners: the daemon's own reads and the apps.

fn owner_of(kind: SessionClientKind, operation: &str) -> SessionOwnerRequest {
    owner(kind, "usage-tests", operation, &format!("correlation-{operation}"))
}

fn daemon_owner(operation: &str) -> SessionOwnerRequest {
    owner_of(SessionClientKind::Daemon, operation)
}

fn reason(error: &TrailError) -> Option<&str> {
    error.details.iter().find(|detail| detail.key == "reason").map(|detail| detail.value.as_str())
}

impl Fixture {
    async fn open(&self, owner: &SessionOwnerRequest) -> SessionHandle {
        self.runtime.open_session(&self.device_id, owner).await.unwrap()
    }

    async fn open_error(&self, owner: &SessionOwnerRequest) -> TrailError {
        self.runtime.open_session(&self.device_id, owner).await.expect_err("the Session does not open")
    }
}

#[tokio::test]
async fn a_passive_owner_never_opens_a_physical_device_nobody_uses() {
    for kind in [SessionClientKind::Desktop, SessionClientKind::Remote, SessionClientKind::Daemon] {
        let fixture = Fixture::new();

        let error = fixture.open_error(&owner_of(kind, "read")).await;

        assert_eq!((error.code, error.retryable), (TrailErrorCode::DeviceNotReady, true));
        assert_eq!(reason(&error), Some("not_in_use"));
        assert_eq!(fixture.adapter.create_count(), 0);
        assert!(!fixture.owns());
        fixture.runtime.shutdown().await;
    }
}

#[tokio::test]
async fn a_passive_owner_is_told_which_trail_holds_the_device() {
    let fixture = Fixture::new();
    fixture.registry.set_foreign_holder(&fixture.device_id);

    let error = fixture.open_error(&daemon_owner("read")).await;

    assert_eq!(error.code, TrailErrorCode::DeviceInUse);
    assert_eq!(fixture.adapter.create_count(), 0);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_runner_lost_under_a_passive_owner_brings_back_no_new_generation() {
    let fixture = Fixture::new();
    fixture.open(&cli_owner("tap")).await.close();
    let gone = TrailError::new(TrailErrorCode::RunnerUnavailable, "The Runner is gone.").retryable(true);
    fixture.adapter.set_fault(Some(FakeStageFault::new(gone)), FakeSessionStage::Ping);

    let error = fixture.open_error(&daemon_owner("read")).await;

    assert_eq!(reason(&error), Some("not_in_use"));
    fixture.wait_for_no_session().await;
    assert_eq!(fixture.adapter.create_count(), 1);
    assert!(!fixture.owns());
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_passive_lease_keeps_no_session_it_retires_when_the_last_directed_command_is_idle() {
    let fixture = Fixture::new();
    let command = fixture.open(&cli_owner("tap")).await;
    let reader = fixture.open(&daemon_owner("observe")).await;
    assert_eq!(reader.access().session_id(), command.access().session_id());

    // While the command holds its lease nothing retires.
    fixture.clock.advance_by(100);
    fixture.runtime.retire_idle_sessions();
    command.access().ping().await.unwrap();

    command.close();
    fixture.clock.advance_by(9);
    // A reader that comes and goes is no activity: the idle time still counts from the command.
    fixture.open(&daemon_owner("visit")).await.close();
    fixture.clock.advance_by(1);
    fixture.runtime.retire_idle_sessions();

    fixture.wait_for_no_session().await;
    assert!(!fixture.owns());
    reader.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn opening_on_purpose_signals_the_refused_readers_and_a_refused_reader_signals_nothing() {
    let fixture = Fixture::new();
    let mut openings = fixture.runtime.session_openings();
    let _ = fixture.open_error(&daemon_owner("read")).await;
    assert!(openings.next().now_or_never().is_none());

    let handle = fixture.open(&cli_owner("tap")).await;
    assert_eq!(openings.next().now_or_never(), Some(Some(())));

    // The Session is open: neither another command nor a reader opens it again.
    fixture.open(&cli_owner("tap")).await.close();
    fixture.open(&daemon_owner("read")).await.close();
    assert!(openings.next().now_or_never().is_none());
    handle.close();
    fixture.runtime.shutdown().await;
    assert_eq!(openings.next().await, None);
}

#[tokio::test]
async fn a_virtual_device_still_opens_for_the_apps_and_their_lease_keeps_it() {
    let device = make_simulator();
    let device_id = device.device_id.clone();
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device]));
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let runtime =
        runtime_over("daemon-usage-virtual-passive", adapter.clone(), clock.clone(), RecordingOwnershipRegistry::new());

    let handle = runtime.open_session(&device_id, &owner_of(SessionClientKind::Desktop, "mirror")).await.unwrap();
    clock.advance_by(100);
    runtime.retire_idle_sessions();

    handle.access().ping().await.unwrap();
    assert_eq!(adapter.create_count(), 1);
    handle.close();
    runtime.shutdown().await;
}

struct TransientReconnectAdapter {
    base: FakeSessionAdapter,
    expecting: AtomicBool,
}

impl Capabilities for TransientReconnectAdapter {}

#[async_trait]
impl DeviceDiscoveryProvider for TransientReconnectAdapter {
    fn adapter_id(&self) -> String {
        self.base.adapter_id()
    }

    async fn host_platform_configuration(&self) -> HostPlatformConfiguration {
        self.base.host_platform_configuration().await
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        self.base.discover_devices().await
    }
}

#[async_trait]
impl SessionAdapter for TransientReconnectAdapter {
    fn namespace(&self) -> DeviceNamespace {
        self.base.namespace()
    }

    async fn probe_host_readiness(&self) -> TrailResult<HostReadinessProbe> {
        self.base.probe_host_readiness().await
    }

    async fn host_toolchain_evidence(&self) -> Option<HostToolchainEvidence> {
        self.base.host_toolchain_evidence().await
    }

    async fn resolve_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        self.base.resolve_device(device_id).await
    }

    async fn start_device(&self, device_id: &DeviceId) -> TrailResult<DeviceStartResult> {
        self.base.start_device(device_id).await
    }

    async fn stop_device(&self, device_id: &DeviceId) -> TrailResult<DeviceStopResult> {
        self.base.stop_device(device_id).await
    }

    fn check_restart(&self, _device_id: &DeviceId) -> TrailResult<()> {
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "Restart is unavailable."))
    }

    async fn restart_device(&self, device_id: &DeviceId) -> TrailResult<DeviceRestartResult> {
        self.base.restart_device(device_id).await
    }

    async fn create_session(
        &self,
        device: &DeviceDescriptor,
        token: &GenerationToken,
        policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        self.base.create_session(device, token, policy).await
    }

    async fn live_power_state(&self, device_id: &DeviceId) -> Option<DeviceObservedState> {
        self.base.live_power_state(device_id).await
    }

    async fn live_preferred_route_available(&self, device_id: &DeviceId) -> bool {
        self.base.live_preferred_route_available(device_id).await
    }

    async fn live_unavailability(&self, device_id: &DeviceId) -> Option<SafeDiagnostic> {
        self.base.live_unavailability(device_id).await
    }

    async fn expects_transient_reconnect(&self, _: &DeviceId) -> bool {
        self.expecting.load(Ordering::SeqCst)
    }

    async fn recover_session_absence(&self, device_id: &DeviceId) -> SessionTeardownReport {
        self.base.recover_session_absence(device_id).await
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        self.base.shutdown_adapter().await
    }
}

#[tokio::test]
async fn an_unsupported_restart_preserves_the_active_session_and_device_ownership() {
    let device = make_physical();
    let device_id = device.device_id.clone();
    let adapter =
        Arc::new(TransientReconnectAdapter { base: physical_adapter(device), expecting: AtomicBool::new(false) });
    let registry = RecordingOwnershipRegistry::new();
    let runtime = runtime_over("daemon-use", adapter, Arc::new(FakeRuntimeClock::new(0)), registry.clone());
    let handle = runtime.open_session(&device_id, &cli_owner("hold")).await.unwrap();

    let error = runtime.restart_device(&device_id).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(registry.owns(&device_id));
    handle.access().ping().await.unwrap();
    handle.close();
    runtime.shutdown().await;
}

#[tokio::test]
async fn an_expected_transient_reconnect_reopens_the_session_quietly_without_flashing_reconnecting() {
    let device = make_physical();
    let device_id = device.device_id.clone();
    let adapter =
        Arc::new(TransientReconnectAdapter { base: physical_adapter(device), expecting: AtomicBool::new(false) });
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let runtime = runtime_over("daemon-transient", adapter.clone(), clock, RecordingOwnershipRegistry::new());
    let observed_states = Arc::new(Mutex::new(Vec::<DeviceUsageState>::new()));
    let watcher = {
        let (runtime, device_id, observed) = (runtime.clone(), device_id.clone(), observed_states.clone());
        let mut changes = runtime.usage_changes();
        tokio::spawn(async move {
            while changes.next().await.is_some() {
                if let Some(usage) = runtime.device_usage().remove(&device_id) {
                    let mut states = observed.lock().unwrap();
                    if states.last() != Some(&usage.state) {
                        states.push(usage.state);
                    }
                }
            }
        })
    };

    let initial = runtime.use_device(&device_id, Duration::from_secs(10)).await.unwrap();
    assert_eq!(initial.state, DeviceUsageState::InUse);
    assert_eq!(runtime.session_snapshots().first().map(|snapshot| snapshot.generation), Some(1));

    // Retire generation 1 while the adapter declares an expected brief USB mode switch.
    adapter.expecting.store(true, Ordering::SeqCst);
    runtime.invalidate_session(
        &device_id,
        TrailError::new(TrailErrorCode::DeviceNotReady, "The device's USB mode switched.").retryable(true),
    );
    eventually(async || runtime.session_snapshots().first().map(|snapshot| snapshot.generation) == Some(2)).await;
    settle().await;
    assert_eq!(runtime.device_usage().remove(&device_id).map(|usage| usage.state), Some(DeviceUsageState::InUse));
    assert!(!observed_states.lock().unwrap().contains(&DeviceUsageState::Reconnecting));
    runtime.shutdown().await;
    watcher.abort();
}

#[tokio::test]
async fn a_session_that_stays_open_30_s_starts_the_backoff_over() {
    let fixture = Fixture::new();
    fixture.use_it().await;

    // Moves the Session clock one second at a time, giving the keeper time to park its sleep.
    let advance = async |seconds: usize, creations: usize| {
        for _ in 0..seconds {
            settle().await;
            fixture.clock.advance_by(SECOND);
            settle().await;
            if fixture.adapter.create_count() == creations {
                return true;
            }
        }
        fixture.adapter.create_count() == creations
    };
    let settled = async || eventually(async || fixture.state() == Some(DeviceUsageState::InUse)).await;
    let lose = || fixture.lose_session("The tunnel dropped.");

    // Two short Sessions in a row: the first waits at most 5 s, the second 8 to 10 s.
    lose();
    assert!(advance(5, 2).await);
    settled().await;
    lose();
    assert!(!advance(7, 3).await);
    assert!(advance(3, 3).await);
    settled().await;

    // The third lives 30 s: it reopens at once, and the next short one waits 5 s, not 16 s.
    settle().await;
    fixture.clock.advance_by(30 * SECOND);
    lose();
    eventually(async || fixture.adapter.create_count() == 4).await;
    settled().await;
    lose();
    assert!(advance(5, 5).await);
    fixture.runtime.shutdown().await;
}
