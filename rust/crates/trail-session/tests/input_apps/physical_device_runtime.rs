//! What a physical adapter inherits from the Runtime contract, without any adapter code of its own.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{
    Buffering, Capabilities, DeviceId, DeviceNamespace, SharedClock, TrailError, TrailErrorCode, TrailResult,
    event_stream,
};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceDisconnection, DeviceDiscoveryProvider, DeviceObservedState,
    DeviceTransport, PhysicalDeviceConnection, PhysicalDeviceDiagnostic, SafeDiagnostic,
};
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, SessionClientKind, SessionOperationKind,
    SessionOwnerRequest, SessionSetupFailure, SessionTeardownReport,
};
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage, FakeStageFault};
use trail_session::{
    RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy, SessionAdapter, SessionHandle,
};

use crate::input_apps::support::{owner, started_device};

fn device(state: DeviceObservedState, diagnostic: Option<SafeDiagnostic>) -> DeviceDescriptor {
    let id = DeviceId::new(DeviceNamespace::IosDevice, "00008150-0001").unwrap();
    let mut init = DeviceDescriptorInit::new(id, "iPhone", "iOS 27.2", state, 1);
    init.boot_identity = (state == DeviceObservedState::Started).then(|| "boot-physical".to_owned());
    init.diagnostic = diagnostic;
    init.physical_connection = Some(
        PhysicalDeviceConnection::new([DeviceTransport::Usb], DeviceTransport::Usb, "iPhone18,1", None, None).unwrap(),
    );
    DeviceDescriptor::new(init).unwrap()
}

/// Implements only what the trait requires, so the test exercises the contract's defaults.
struct MinimalPhysicalAdapter {
    device: DeviceDescriptor,
}

impl Capabilities for MinimalPhysicalAdapter {}

#[async_trait]
impl DeviceDiscoveryProvider for MinimalPhysicalAdapter {
    fn adapter_id(&self) -> String {
        "minimal-ios-device".to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(vec![self.device.clone()])
    }
}

#[async_trait]
impl SessionAdapter for MinimalPhysicalAdapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosDevice
    }

    async fn resolve_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        if *device_id != self.device.device_id {
            return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "Unknown device."));
        }
        Ok(self.device.clone())
    }

    async fn create_session(
        &self,
        _device: &DeviceDescriptor,
        _token: &GenerationToken,
        _policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        Err(SessionSetupFailure {
            error: TrailError::new(TrailErrorCode::CapabilityUnavailable, "Not part of this test."),
            resource_absence_proven: true,
        })
    }

    async fn recover_session_absence(&self, _device_id: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        Vec::new()
    }
}

fn physical_adapter(device: &DeviceDescriptor) -> Arc<FakeSessionAdapter> {
    Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-ios-device",
        DeviceNamespace::IosDevice,
        vec![device.clone()],
        None,
        None,
        None,
    ))
}

/// A runtime whose power watch only answers change signals.
fn watched_runtime(daemon: &str, adapter: Arc<FakeSessionAdapter>) -> Arc<RuntimeCoordinator> {
    let mut configuration = RuntimeCoordinatorConfiguration::new(daemon, vec![adapter]);
    configuration.policy =
        RuntimePolicy { device_power_watch_interval_nanoseconds: 3_600_000_000_000, ..RuntimePolicy::DEFAULT };
    configuration.clock = Arc::new(FakeRuntimeClock::new(0)) as SharedClock;
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    RuntimeCoordinator::new(configuration).unwrap()
}

async fn wait_until_fenced(handle: &SessionHandle) {
    let mut fenced = false;
    for _ in 0..1_000_000 {
        match handle.access().ping().await {
            Ok(_) => tokio::task::yield_now().await,
            Err(error) => fenced = error.code == TrailErrorCode::SessionStale,
        }
        if fenced {
            break;
        }
    }
    assert!(fenced);
}

/// The first failure of reopening the device that is not the retiring Session's.
async fn reopen_failure(
    runtime: &RuntimeCoordinator,
    device_id: &DeviceId,
    owner: &SessionOwnerRequest,
) -> Option<TrailError> {
    for _ in 0..1_000 {
        match runtime.open_session(device_id, owner).await {
            Ok(next) => {
                next.close();
                tokio::task::yield_now().await;
            }
            Err(error) => {
                assert_ne!(error.code, TrailErrorCode::SessionStale, "unexpected: {error:?}");
                return Some(error);
            }
        }
    }
    None
}

#[tokio::test]
async fn a_physical_adapter_cannot_start_or_stop_the_users_device() {
    let adapter = MinimalPhysicalAdapter { device: device(DeviceObservedState::Started, None) };

    let started = adapter.start_device(&adapter.device.device_id).await.unwrap();
    assert!(started.already_started);

    let error = adapter
        .stop_device(&adapter.device.device_id)
        .await
        .expect_err("A physical device must never be stopped by Trail.");
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
}

#[tokio::test]
async fn a_device_that_is_not_ready_cannot_be_started_either() {
    let adapter = MinimalPhysicalAdapter {
        device: device(
            DeviceObservedState::Unavailable,
            Some(PhysicalDeviceDiagnostic::DeveloperModeDisabled.diagnostic()),
        ),
    };

    let error =
        adapter.start_device(&adapter.device.device_id).await.expect_err("Trail cannot make a physical device ready.");
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
}

#[tokio::test]
async fn simulator_and_physical_adapters_route_side_by_side_by_namespace() {
    let physical = device(DeviceObservedState::Started, None);
    let simulator_id = DeviceId::new(DeviceNamespace::IosSimulator, "sim").unwrap();
    let simulator = started_device(&simulator_id, "boot-sim");
    let simulator_adapter = Arc::new(FakeSessionAdapter::new(vec![simulator.clone()]));
    let mut configuration =
        RuntimeCoordinatorConfiguration::new("daemon-physical", vec![simulator_adapter, physical_adapter(&physical)]);
    configuration.clock = Arc::new(FakeRuntimeClock::new(0)) as SharedClock;
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    let runtime = RuntimeCoordinator::new(configuration).unwrap();
    let owner = owner(SessionClientKind::Test, "physical-runtime-tests", "physical.route", "route");

    let snapshot = runtime.discover_devices().await;
    let ids: Vec<&DeviceId> = snapshot.devices.iter().map(|device| &device.device_id).collect();
    assert_eq!(ids, [&simulator.device_id, &physical.device_id]);
    let hardware_model = snapshot
        .devices
        .last()
        .and_then(|device| device.physical_connection.as_ref())
        .map(|connection| connection.hardware_model.as_str());
    assert_eq!(hardware_model, Some("iPhone18,1"));

    let session_device = runtime
        .with_session(&physical.device_id, &owner, SessionOperationKind::Change, |access| async move {
            Ok(access.device_id().clone())
        })
        .await
        .unwrap();
    assert_eq!(session_device, physical.device_id);
}

#[tokio::test]
async fn a_physical_device_that_drops_off_its_transport_loses_its_session_the_next_acquire_is_a_new_generation() {
    let device = device(DeviceObservedState::Started, None);
    let adapter = physical_adapter(&device);
    let runtime = watched_runtime("daemon-physical-power", adapter.clone());
    let (signal, changes) = event_stream(Buffering::Unbounded);
    runtime.start_power_watch(changes);
    let owner = owner(SessionClientKind::Test, "physical-power", "physical.power", "power");
    adapter.set_live_power_state(Some(DeviceObservedState::Started), &device.device_id);
    let handle = runtime.open_session(&device.device_id, &owner).await.unwrap();
    let first_generation = handle.access().generation();

    // The transport the generation rides on is gone: the presence monitor's change signal makes
    // the power watch end the Session.
    adapter.set_live_power_state(Some(DeviceObservedState::Unavailable), &device.device_id);
    signal.send(());
    wait_until_fenced(&handle).await;
    handle.close();

    // The device is back; reopening is the Runtime's job, on the next lease.
    adapter.set_live_power_state(Some(DeviceObservedState::Started), &device.device_id);
    let next = runtime.open_session(&device.device_id, &owner).await.unwrap();
    assert_eq!(next.access().generation(), first_generation + 1);
    next.close();
    signal.finish();
    runtime.shutdown().await;
}

#[tokio::test]
async fn a_lost_transport_reports_device_disconnected_even_when_its_teardown_cannot_reach_the_device() {
    let device = device(DeviceObservedState::Started, None);
    let adapter = physical_adapter(&device);
    let runtime = watched_runtime("daemon-physical-disconnect", adapter.clone());
    let (signal, changes) = event_stream(Buffering::Unbounded);
    runtime.start_power_watch(changes);
    let owner = owner(SessionClientKind::Test, "physical-disconnect", "physical.disconnect", "disconnect");
    adapter.set_live_power_state(Some(DeviceObservedState::Started), &device.device_id);
    let handle = runtime.open_session(&device.device_id, &owner).await.unwrap();

    // The guest side is out of reach: teardown and recovery cannot prove it gone.
    adapter.set_teardown_absence_proven(false);
    adapter.set_recovery_absence_proven(false);
    adapter.set_live_power_state(Some(DeviceObservedState::Unavailable), &device.device_id);
    signal.send(());
    wait_until_fenced(&handle).await;
    handle.close();

    let reported = reopen_failure(&runtime, &device.device_id, &owner).await;
    assert_eq!(reported.as_ref().map(DeviceDisconnection::is_device_disconnection), Some(true));
    assert_eq!(reported.map(|error| error.code), Some(TrailErrorCode::DeviceNotReady));

    // The device is back but what the generation left still cannot be proven gone: "reconnect it"
    // no longer helps, the recovery's own failure is said.
    adapter.set_live_power_state(Some(DeviceObservedState::Started), &device.device_id);
    let mut after_return = None;
    for _ in 0..1_000 {
        match runtime.open_session(&device.device_id, &owner).await {
            Ok(next) => next.close(),
            Err(error) if error.code != TrailErrorCode::SessionStale && !error.is_device_disconnection() => {
                after_return = Some(error);
                break;
            }
            Err(_) => {}
        }
        tokio::task::yield_now().await;
    }
    assert_eq!(after_return.map(|error| error.code), Some(TrailErrorCode::RunnerUnavailable));
    signal.finish();
    runtime.shutdown().await;
}

#[tokio::test]
async fn a_ping_that_meets_the_disconnect_before_the_power_watch_retires_with_device_disconnected_too() {
    let device = device(DeviceObservedState::Started, None);
    let adapter = physical_adapter(&device);
    let runtime = watched_runtime("daemon-physical-ping-disconnect", adapter.clone());
    let owner = owner(SessionClientKind::Test, "physical-ping-disconnect", "physical.disconnect", "ping-disconnect");
    adapter.set_live_power_state(Some(DeviceObservedState::Started), &device.device_id);
    let handle = runtime.open_session(&device.device_id, &owner).await.unwrap();

    adapter.set_teardown_absence_proven(false);
    adapter.set_recovery_absence_proven(false);
    adapter.set_live_power_state(Some(DeviceObservedState::Unavailable), &device.device_id);
    adapter.set_fault(
        Some(FakeStageFault::new(TrailError::device_disconnected(&device.device_id))),
        FakeSessionStage::Ping,
    );
    assert!(handle.access().ping().await.is_err());
    handle.close();

    let reported = reopen_failure(&runtime, &device.device_id, &owner).await;
    assert_eq!(reported.as_ref().map(DeviceDisconnection::is_device_disconnection), Some(true));
    runtime.shutdown().await;
}
