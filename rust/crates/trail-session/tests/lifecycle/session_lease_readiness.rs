use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

use async_trait::async_trait;
use trail_base::{Capabilities, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceDescriptor, DeviceDisconnection, DeviceDiscoveryProvider, DeviceOwnershipRegistry, PhysicalDeviceDiagnostic,
    UnsharedDeviceOwnershipRegistry,
};
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, SessionOperationKind, SessionOwnerRequest,
    SessionSetupFailure, SessionTeardownReport,
};
use trail_session::{RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy, SessionAdapter};

use crate::lifecycle::helpers::{named_device, suffixed_owner};
use crate::lifecycle::recording_ownership_registry::RecordingOwnershipRegistry;

#[tokio::test]
async fn publication_and_reacquire_use_the_lease_fence_never_the_functional_ping() {
    let fixture = fixture();
    for suffix in ["first", "second"] {
        let handle = fixture.runtime.open_session(&fixture.device.device_id, &owner(suffix)).await.unwrap();
        handle.access().confirm_lease_readiness().await.unwrap();
        handle.close();
    }

    assert_eq!(fixture.probe.counts().functional_pings, 0);
    // Publication, one reacquire and two explicit lease pings.
    assert_eq!(fixture.probe.counts().lease_fences, 4);

    fixture
        .runtime
        .with_session(
            &fixture.device.device_id,
            &owner("functional"),
            SessionOperationKind::Change,
            |access| async move { access.ping().await },
        )
        .await
        .unwrap();
    assert_eq!(fixture.probe.counts().functional_pings, 1);

    let report = fixture.runtime.shutdown().await;
    assert!(report.cleanup_failures.is_empty());
}

#[tokio::test]
async fn a_failed_lease_fence_retires_the_generation() {
    let fixture = fixture();
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &owner("fence")).await.unwrap();
    fixture.probe.counts().fail_lease_fence = true;
    handle.access().confirm_lease_readiness().await.unwrap_err();
    handle.close();
    assert_eq!(fixture.probe.counts().functional_pings, 0);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_caller_cancelled_during_the_lease_fence_leaves_the_generation_alive() {
    let fixture = fixture();
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &owner("cancel")).await.unwrap();
    fixture.probe.counts().slow_lease_fence = true;
    let access = handle.access().clone();
    let attempt = tokio::spawn(async move { access.confirm_lease_readiness().await });
    // Cancelled inside the fence, never before it began.
    while fixture.probe.counts().slow_fences_entered == 0 {
        tokio::task::yield_now().await;
    }
    attempt.abort();
    let _ = attempt.await;
    fixture.probe.counts().slow_lease_fence = false;
    // A retired generation answers stale; a live one passes its fence.
    handle.access().confirm_lease_readiness().await.unwrap();
    handle.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_fence_that_finds_the_runner_gone_opens_the_next_generation_inside_the_same_open() {
    let fixture = fixture();
    let first = fixture.runtime.open_session(&fixture.device.device_id, &owner("before-loss")).await.unwrap();
    let first_generation = first.access().generation();
    first.close();

    fixture.probe.fail_lease_fences(runner_lost(), 1);
    let second = fixture.runtime.open_session(&fixture.device.device_id, &owner("after-loss")).await.unwrap();
    let second_generation = second.access().generation();
    second.close();

    assert_eq!(second_generation, first_generation + 1);
    assert_eq!(fixture.probe.counts().created_sessions, 2);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_runner_still_lost_on_the_next_generation_is_reported_after_one_reopen() {
    let fixture = fixture();
    let first = fixture.runtime.open_session(&fixture.device.device_id, &owner("before-loss")).await.unwrap();
    first.close();

    fixture.probe.fail_lease_fences(runner_lost(), usize::MAX);
    let mut code = None;
    match fixture.runtime.open_session(&fixture.device.device_id, &owner("still-lost")).await {
        Ok(handle) => handle.close(),
        Err(error) => code = Some(error.code),
    }

    assert_eq!(code, Some(TrailErrorCode::RunnerUnavailable));
    assert_eq!(fixture.probe.counts().created_sessions, 2);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_fence_that_fails_for_another_cause_retires_without_opening_again() {
    let failures = [
        TrailError::new(TrailErrorCode::DeviceNotReady, "Lease fence failed.").retryable(true),
        TrailError::new(TrailErrorCode::Timeout, "Lease fence timed out.").retryable(true),
        TrailError::new(TrailErrorCode::RunnerUnavailable, "The device was disconnected.")
            .retryable(true)
            .detail("reason", PhysicalDeviceDiagnostic::DeviceDisconnected.as_str()),
    ];
    for failure in failures {
        let fixture = fixture();
        let first = fixture.runtime.open_session(&fixture.device.device_id, &owner("before-failure")).await.unwrap();
        first.close();

        fixture.probe.fail_lease_fences(failure.clone(), 1);
        let error = fixture.runtime.open_session(&fixture.device.device_id, &owner("failure")).await.unwrap_err();
        assert_eq!(error, failure);

        assert_eq!(fixture.probe.counts().created_sessions, 1, "{failure:?}");
        fixture.runtime.shutdown().await;
    }
}

#[tokio::test]
async fn a_read_whose_runner_was_lost_under_it_runs_once_more_on_the_next_generation() {
    let fixture = fixture();
    let attempts = AtomicUsize::new(0);
    let (attempts_ref, fixture_ref) = (&attempts, &fixture);
    let generation = fixture
        .runtime
        .with_session(&fixture.device.device_id, &owner("read"), SessionOperationKind::Read, move |access| async move {
            if attempts_ref.fetch_add(1, Ordering::SeqCst) + 1 == 1 {
                lose_runner(fixture_ref)?;
            }
            Ok(access.generation())
        })
        .await
        .unwrap();

    assert_eq!(generation, 2);
    assert_eq!(attempts.load(Ordering::SeqCst), 2);
    assert_eq!(fixture.probe.counts().created_sessions, 2);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_read_that_loses_the_runner_again_on_the_next_generation_reports_the_second_failure() {
    let fixture = fixture();
    let attempts = AtomicUsize::new(0);
    let (attempts_ref, fixture_ref) = (&attempts, &fixture);
    let error = fixture
        .runtime
        .with_session(&fixture.device.device_id, &owner("read"), SessionOperationKind::Read, move |_| async move {
            attempts_ref.fetch_add(1, Ordering::SeqCst);
            lose_runner::<()>(fixture_ref)
        })
        .await
        .unwrap_err();

    assert_eq!(error, runner_lost());
    assert_eq!(attempts.load(Ordering::SeqCst), 2);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_change_whose_runner_was_lost_is_not_repeated_and_the_next_operation_opens_a_new_generation() {
    let fixture = fixture();
    let attempts = AtomicUsize::new(0);
    let (attempts_ref, fixture_ref) = (&attempts, &fixture);
    let error = fixture
        .runtime
        .with_session(&fixture.device.device_id, &owner("change"), SessionOperationKind::Change, move |_| async move {
            attempts_ref.fetch_add(1, Ordering::SeqCst);
            lose_runner::<()>(fixture_ref)
        })
        .await
        .unwrap_err();
    assert_eq!(error, runner_lost());
    let next = fixture
        .runtime
        .with_session(
            &fixture.device.device_id,
            &owner("after-change"),
            SessionOperationKind::Change,
            |access| async move { Ok(access.generation()) },
        )
        .await
        .unwrap();

    assert_eq!(attempts.load(Ordering::SeqCst), 1);
    assert_eq!(next, 2);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_read_whose_failure_left_the_generation_alive_is_not_repeated() {
    let fixture = fixture();
    let attempts = AtomicUsize::new(0);
    let attempts_ref = &attempts;
    let error = fixture
        .runtime
        .with_session(&fixture.device.device_id, &owner("read"), SessionOperationKind::Read, move |_| async move {
            attempts_ref.fetch_add(1, Ordering::SeqCst);
            Err::<(), _>(runner_lost())
        })
        .await
        .unwrap_err();

    assert_eq!(error, runner_lost());
    assert_eq!(attempts.load(Ordering::SeqCst), 1);
    assert_eq!(fixture.probe.counts().created_sessions, 1);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_device_disconnected_under_its_session_is_announced_to_the_adapter_once_before_the_next_generation() {
    let fixture = fixture();
    let device_id = &fixture.device.device_id;
    let first = fixture.runtime.open_session(device_id, &owner("first")).await.unwrap();
    first.close();
    fixture.runtime.invalidate_session(device_id, TrailError::device_disconnected(device_id));
    let second = fixture.runtime.open_session(device_id, &owner("second")).await.unwrap();
    second.close();
    let after_return = fixture.probe.counts().returned_devices.clone();
    fixture.runtime.invalidate_session(device_id, runner_lost());
    let third = fixture.runtime.open_session(device_id, &owner("third")).await.unwrap();
    third.close();

    assert_eq!(after_return, std::slice::from_ref(device_id));
    assert_eq!(fixture.probe.counts().returned_devices, std::slice::from_ref(device_id));
    assert_eq!(fixture.probe.counts().created_sessions, 3);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_device_surrendered_to_another_trail_and_taken_back_is_announced_to_the_adapter_once() {
    let registry = Arc::new(RecordingOwnershipRegistry::default());
    let fixture = fixture_with(registry.clone());
    let device_id = &fixture.device.device_id;
    let first = fixture.runtime.open_session(device_id, &owner("first")).await.unwrap();
    first.close();
    let mut ownership_changes = registry.owned_devices();
    registry.ask(device_id).await;
    while let Some(owned) = ownership_changes.next().await {
        if !owned.contains(device_id) {
            break;
        }
    }
    registry.withdraw(device_id);

    let second = fixture.runtime.open_session(device_id, &owner("second")).await.unwrap();
    second.close();

    assert_eq!(fixture.probe.counts().returned_devices, std::slice::from_ref(device_id));
    assert_eq!(fixture.probe.counts().created_sessions, 2);
    fixture.runtime.shutdown().await;
}

/// What a Runner connection does when its Runner dies mid-read: the generation retires and the read
/// fails with the Runner's error.
fn lose_runner<T>(fixture: &Fixture) -> TrailResult<T> {
    fixture.runtime.invalidate_session(&fixture.device.device_id, runner_lost());
    Err(runner_lost())
}

fn runner_lost() -> TrailError {
    TrailError::new(TrailErrorCode::RunnerUnavailable, "The Android Runner TCP connection closed unexpectedly.")
        .retryable(true)
}

fn owner(suffix: &str) -> SessionOwnerRequest {
    suffixed_owner("lease-readiness", "lease.readiness", suffix)
}

struct Fixture {
    runtime: Arc<RuntimeCoordinator>,
    device: DeviceDescriptor,
    probe: Arc<LeaseReadinessProbe>,
}

fn fixture() -> Fixture {
    fixture_with(Arc::new(UnsharedDeviceOwnershipRegistry::new()))
}

fn fixture_with(ownership: Arc<dyn DeviceOwnershipRegistry>) -> Fixture {
    let device = named_device(DeviceNamespace::IosSimulator, "lease-readiness", "Lease Readiness Device", "Fake");
    let probe = Arc::new(LeaseReadinessProbe::default());
    let adapter = Arc::new(LeaseReadinessAdapter { device: device.clone(), probe: probe.clone() });
    let mut configuration = RuntimeCoordinatorConfiguration::new("daemon-lease-readiness", vec![adapter]);
    configuration.ownership = ownership;
    let runtime = RuntimeCoordinator::new(configuration).unwrap();
    runtime.start_ownership_watch();
    Fixture { runtime, device, probe }
}

#[derive(Default)]
struct Counts {
    functional_pings: usize,
    lease_fences: usize,
    fail_lease_fence: bool,
    fence_failure: Option<TrailError>,
    fence_failures_left: usize,
    created_sessions: usize,
    returned_devices: Vec<DeviceId>,
    slow_lease_fence: bool,
    slow_fences_entered: usize,
}

#[derive(Default)]
struct LeaseReadinessProbe(Mutex<Counts>);

impl LeaseReadinessProbe {
    fn counts(&self) -> MutexGuard<'_, Counts> {
        self.0.lock().unwrap()
    }

    /// The next `count` lease fences fail with `failure`.
    fn fail_lease_fences(&self, failure: TrailError, count: usize) {
        let mut counts = self.counts();
        counts.fence_failure = Some(failure);
        counts.fence_failures_left = count;
    }

    /// Whether this fence is slow; a slow one is counted as entered.
    fn enter_lease_fence(&self) -> bool {
        let mut counts = self.counts();
        if counts.slow_lease_fence {
            counts.slow_fences_entered += 1;
        }
        counts.slow_lease_fence
    }

    fn record_lease_fence(&self) -> TrailResult<()> {
        let mut counts = self.counts();
        counts.lease_fences += 1;
        if counts.fence_failures_left > 0
            && let Some(failure) = counts.fence_failure.clone()
        {
            counts.fence_failures_left -= 1;
            return Err(failure);
        }
        if counts.fail_lease_fence {
            return Err(TrailError::new(TrailErrorCode::DeviceNotReady, "Lease fence failed.").retryable(true));
        }
        Ok(())
    }
}

/// Models an adapter whose Runner starts on demand: only `ping` would start it.
struct LeaseReadinessConnection {
    probe: Arc<LeaseReadinessProbe>,
}

impl Capabilities for LeaseReadinessConnection {}

#[async_trait]
impl DeviceSessionConnection for LeaseReadinessConnection {
    async fn ping(&self) -> TrailResult<()> {
        self.probe.counts().functional_pings += 1;
        Ok(())
    }

    async fn confirm_lease_readiness(&self) -> TrailResult<()> {
        if self.probe.enter_lease_fence() {
            // A slow fence only ends by its caller going away.
            std::future::pending::<()>().await;
        }
        self.probe.record_lease_fence()
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }
}

struct LeaseReadinessAdapter {
    device: DeviceDescriptor,
    probe: Arc<LeaseReadinessProbe>,
}

impl Capabilities for LeaseReadinessAdapter {}

#[async_trait]
impl DeviceDiscoveryProvider for LeaseReadinessAdapter {
    fn adapter_id(&self) -> String {
        "lease-readiness-adapter".to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(vec![self.device.clone()])
    }
}

#[async_trait]
impl SessionAdapter for LeaseReadinessAdapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosSimulator
    }

    async fn resolve_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        if *device_id != self.device.device_id {
            return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "Unexpected lease readiness device."));
        }
        Ok(self.device.clone())
    }

    async fn create_session(
        &self,
        _device: &DeviceDescriptor,
        _token: &GenerationToken,
        _policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        self.probe.counts().created_sessions += 1;
        Ok(Arc::new(LeaseReadinessConnection { probe: self.probe.clone() }))
    }

    async fn device_returned(&self, device_id: &DeviceId) {
        self.probe.counts().returned_devices.push(device_id.clone());
    }

    async fn recover_session_absence(&self, _device_id: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        Vec::new()
    }
}
