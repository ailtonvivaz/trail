//! A Session open that demands a device restart gets one, once.

use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_base::{Capabilities, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceDiscoveryProvider, DeviceObservedState, DeviceStartResult,
};
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, SessionClientKind, SessionOwnerRequest,
    SessionSetupFailure, SessionTeardownReport,
};
use trail_session::{
    DeviceRecovery, RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy, SessionAdapter,
};

use crate::devices::support::owner;

#[derive(Debug, Clone, Copy)]
struct Counts {
    restart_demands: usize,
    starts: usize,
    creations: usize,
}

struct RecoveryRecorder(Mutex<Counts>);

impl RecoveryRecorder {
    fn new(restart_demands: usize) -> Self {
        Self(Mutex::new(Counts { restart_demands, starts: 0, creations: 0 }))
    }

    fn counts(&self) -> Counts {
        *self.0.lock().unwrap()
    }

    fn record_start(&self) {
        self.0.lock().unwrap().starts += 1;
    }

    /// True while the adapter must still reject the Session with a restart demand.
    fn record_creation(&self) -> bool {
        let mut counts = self.0.lock().unwrap();
        counts.creations += 1;
        if counts.restart_demands == 0 {
            return false;
        }
        counts.restart_demands -= 1;
        true
    }
}

struct RecoveryAdapter {
    device: DeviceDescriptor,
    recorder: Arc<RecoveryRecorder>,
}

impl Capabilities for RecoveryAdapter {}

#[async_trait]
impl DeviceDiscoveryProvider for RecoveryAdapter {
    fn adapter_id(&self) -> String {
        "device-recovery-adapter".to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(vec![self.device.clone()])
    }
}

#[async_trait]
impl SessionAdapter for RecoveryAdapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosSimulator
    }

    async fn resolve_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        if *device_id != self.device.device_id {
            return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "Unexpected recovery device."));
        }
        Ok(self.device.clone())
    }

    async fn start_device(&self, device_id: &DeviceId) -> TrailResult<DeviceStartResult> {
        self.recorder.record_start();
        Ok(DeviceStartResult { device: self.resolve_device(device_id).await?, already_started: false })
    }

    async fn create_session(
        &self,
        device: &DeviceDescriptor,
        _: &GenerationToken,
        _: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        if self.recorder.record_creation() {
            return Err(SessionSetupFailure {
                error: DeviceRecovery::restart_required(
                    "The device booted without its display.",
                    &device.device_id,
                    "display_unavailable",
                ),
                resource_absence_proven: true,
            });
        }
        Ok(Arc::new(RecoveryConnection))
    }

    async fn recover_session_absence(&self, _: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        Vec::new()
    }
}

struct RecoveryConnection;

impl Capabilities for RecoveryConnection {}

#[async_trait]
impl DeviceSessionConnection for RecoveryConnection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn confirm_lease_readiness(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }
}

struct Fixture {
    runtime: Arc<RuntimeCoordinator>,
    device_id: DeviceId,
    recorder: Arc<RecoveryRecorder>,
}

fn make_fixture(restart_demands: usize) -> Fixture {
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "device-recovery").unwrap();
    let mut init =
        DeviceDescriptorInit::new(device_id.clone(), "Device Recovery", "Fake", DeviceObservedState::Started, 1);
    init.boot_identity = Some("boot-device-recovery".to_owned());
    let recorder = Arc::new(RecoveryRecorder::new(restart_demands));
    let adapter = RecoveryAdapter { device: DeviceDescriptor::new(init).unwrap(), recorder: recorder.clone() };
    let runtime = RuntimeCoordinator::new(RuntimeCoordinatorConfiguration::new(
        "daemon-device-recovery",
        vec![Arc::new(adapter)],
    ))
    .unwrap();
    Fixture { runtime, device_id, recorder }
}

fn recovery_owner(suffix: &str) -> SessionOwnerRequest {
    owner(
        SessionClientKind::Test,
        &format!("device-recovery-{suffix}"),
        "device.recovery",
        &format!("correlation-{suffix}"),
    )
}

#[tokio::test]
async fn a_session_open_that_demands_a_restart_restarts_the_device_once_and_reopens() {
    let fixture = make_fixture(1);

    let handle = fixture.runtime.open_session(&fixture.device_id, &recovery_owner("heal")).await.unwrap();
    handle.close();

    assert_eq!(fixture.recorder.counts().starts, 1);
    assert_eq!(fixture.recorder.counts().creations, 2);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_second_restart_demand_surfaces_instead_of_looping() {
    let fixture = make_fixture(2);

    let error = fixture.runtime.open_session(&fixture.device_id, &recovery_owner("loop")).await.unwrap_err();
    assert!(DeviceRecovery::requires_restart(&error));

    assert_eq!(fixture.recorder.counts().starts, 1);
    assert_eq!(fixture.recorder.counts().creations, 2);
    fixture.runtime.shutdown().await;
}

#[test]
fn other_session_failures_never_restart_the_device() {
    let plain = TrailError::new(TrailErrorCode::DeviceNotReady, "Not ready.").retryable(true);
    assert!(!DeviceRecovery::requires_restart(&plain));

    let device = DeviceId::new(DeviceNamespace::IosSimulator, "plain").unwrap();
    let demand = DeviceRecovery::restart_required("Restart.", &device, "display_unavailable");
    assert!(DeviceRecovery::requires_restart(&demand));
    assert!(demand.retryable);
}
