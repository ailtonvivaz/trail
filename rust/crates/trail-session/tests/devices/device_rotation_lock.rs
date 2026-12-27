//! A device's own rotation lock through its Session: read, set as an ordered mutation, signal.

use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_base::{
    Buffering, Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, EventStream, TrailError, TrailErrorCode,
    TrailResult, event_stream,
};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceDiscoveryProvider, DeviceObservedState, DeviceRotationLock,
    DeviceRotationLockChangeObserving, DeviceRotationLockConnection, DeviceTransport, PhysicalDeviceConnection,
};
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, SessionClientKind, SessionOperationKind,
    SessionOwnerRequest, SessionSetupFailure, SessionTeardownReport,
};
use trail_session::{DeviceSessionAccess, RuntimeCoordinator, RuntimePolicy, SessionAdapter};

use crate::devices::support::{owner, runtime_with};

fn device() -> DeviceDescriptor {
    let id = DeviceId::new(DeviceNamespace::AndroidDevice, "rotation-lock").unwrap();
    let mut init = DeviceDescriptorInit::new(id, "Rotation Lock Device", "Fake", DeviceObservedState::Started, 1);
    init.boot_identity = Some("boot-rotation-lock".to_owned());
    init.physical_connection = Some(
        PhysicalDeviceConnection::new([DeviceTransport::Usb], DeviceTransport::Usb, "Example Phone", None, None)
            .unwrap(),
    );
    DeviceDescriptor::new(init).unwrap()
}

fn rotation_owner(suffix: &str) -> SessionOwnerRequest {
    owner(
        SessionClientKind::Test,
        &format!("rotation-lock-{suffix}"),
        "rotation.lock",
        &format!("correlation-{suffix}"),
    )
}

/// The setting the connection reports, and every change asked of it.
#[derive(Clone)]
struct RotationBox(Arc<Mutex<(DeviceRotationLock, Vec<bool>)>>);

impl RotationBox {
    fn new() -> Self {
        let lock = DeviceRotationLock { automatic: true, changed_by_trail: false, locked_turns: None };
        Self(Arc::new(Mutex::new((lock, Vec::new()))))
    }

    fn lock(&self) -> DeviceRotationLock {
        self.0.lock().unwrap().0.clone()
    }

    fn sets(&self) -> Vec<bool> {
        self.0.lock().unwrap().1.clone()
    }

    fn set(&self, automatic: bool) {
        let mut state = self.0.lock().unwrap();
        state.1.push(automatic);
        state.0 = DeviceRotationLock {
            automatic,
            changed_by_trail: !automatic,
            locked_turns: if automatic { None } else { Some(0) },
        };
    }
}

/// Locks the rotation; signals its changes when it was given a stream.
struct RotationConnection {
    rotation: RotationBox,
    changes: Mutex<Option<EventStream<()>>>,
    signals: bool,
}

impl Capabilities for RotationConnection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn DeviceRotationLockConnection>(|| self.clone());
        if self.signals {
            request.offer::<dyn DeviceRotationLockChangeObserving>(|| self.clone());
        }
    }
}

#[async_trait]
impl DeviceSessionConnection for RotationConnection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }
}

#[async_trait]
impl DeviceRotationLockConnection for RotationConnection {
    async fn rotation_lock(&self) -> TrailResult<DeviceRotationLock> {
        Ok(self.rotation.lock())
    }

    async fn set_rotation_automatic(&self, automatic: bool) -> TrailResult<()> {
        self.rotation.set(automatic);
        Ok(())
    }
}

#[async_trait]
impl DeviceRotationLockChangeObserving for RotationConnection {
    async fn rotation_lock_changes(&self) -> TrailResult<EventStream<()>> {
        self.changes
            .lock()
            .unwrap()
            .take()
            .ok_or_else(|| TrailError::new(TrailErrorCode::Internal, "The rotation lock signal was already taken."))
    }
}

struct PlainConnection;

impl Capabilities for PlainConnection {}

#[async_trait]
impl DeviceSessionConnection for PlainConnection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }
}

struct RotationAdapter {
    device: DeviceDescriptor,
    /// `None`: the device has no rotation lock of its own.
    rotation: Option<RotationBox>,
    /// When set, the connection also signals rotation lock changes on this stream.
    signal: Mutex<Option<EventStream<()>>>,
}

impl Capabilities for RotationAdapter {}

#[async_trait]
impl DeviceDiscoveryProvider for RotationAdapter {
    fn adapter_id(&self) -> String {
        "rotation-lock-adapter".to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(vec![self.device.clone()])
    }
}

#[async_trait]
impl SessionAdapter for RotationAdapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::AndroidDevice
    }

    async fn resolve_device(&self, _device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        Ok(self.device.clone())
    }

    async fn create_session(
        &self,
        _device: &DeviceDescriptor,
        _token: &GenerationToken,
        _policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        let Some(rotation) = &self.rotation else { return Ok(Arc::new(PlainConnection)) };
        let signal = self.signal.lock().unwrap().take();
        let signals = signal.is_some();
        Ok(Arc::new(RotationConnection { rotation: rotation.clone(), changes: Mutex::new(signal), signals }))
    }

    async fn recover_session_absence(&self, _device_id: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        Vec::new()
    }
}

fn runtime(
    rotation: Option<RotationBox>,
    signal: Option<EventStream<()>>,
) -> (Arc<RuntimeCoordinator>, DeviceDescriptor) {
    let device = device();
    let adapter = Arc::new(RotationAdapter { device: device.clone(), rotation, signal: Mutex::new(signal) });
    (runtime_with(vec![adapter], 0).unwrap().runtime, device)
}

#[tokio::test]
async fn a_session_reads_and_changes_its_devices_rotation_lock_through_the_connection_ordered_as_a_mutation() {
    let rotation = RotationBox::new();
    let (runtime, device) = runtime(Some(rotation.clone()), None);
    let (before, receipt, after) = runtime
        .with_session(&device.device_id, &rotation_owner("set"), SessionOperationKind::Change, |access| async move {
            let before = access.rotation_lock().await?;
            let receipt = access.set_rotation_automatic(false).await?;
            let after = access.rotation_lock().await?;
            Ok((before, receipt, after))
        })
        .await
        .unwrap();

    assert_eq!(before.state, DeviceRotationLock { automatic: true, changed_by_trail: false, locked_turns: None });
    assert_eq!(before.device_id, device.device_id);
    assert_eq!(receipt.label, "device.rotation-lock.set");
    assert_eq!(after.state, DeviceRotationLock { automatic: false, changed_by_trail: true, locked_turns: Some(0) });
    assert_eq!(rotation.sets(), vec![false]);
    runtime.shutdown().await;
}

#[tokio::test]
async fn a_connection_without_a_rotation_lock_refuses_it_as_capability_unavailable_read_set_and_signal_alike() {
    let (runtime, device) = runtime(None, None);
    let owner = rotation_owner("plain");
    for operation in ["read", "set", "signal"] {
        let outcome = runtime
            .with_session(
                &device.device_id,
                &owner,
                SessionOperationKind::Change,
                |access: DeviceSessionAccess| async move {
                    match operation {
                        "read" => access.rotation_lock().await.map(|_| ()),
                        "set" => access.set_rotation_automatic(true).await.map(|_| ()),
                        _ => access.observe_rotation_lock_changes().await.map(|_| ()),
                    }
                },
            )
            .await;
        let error = outcome.expect_err(operation);
        assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable, "{operation}");
    }
    runtime.shutdown().await;
}

#[tokio::test]
async fn a_session_exposes_its_connections_rotation_lock_change_signal() {
    let (signal, changes) = event_stream(Buffering::Unbounded);
    let (runtime, device) = runtime(Some(RotationBox::new()), Some(changes));
    let received = runtime
        .with_session(&device.device_id, &rotation_owner("signal"), SessionOperationKind::Change, |access| {
            let signal = signal.clone();
            async move {
                let mut stream = access.observe_rotation_lock_changes().await?;
                signal.send(());
                Ok(stream.next().await.is_some())
            }
        })
        .await
        .unwrap();
    assert!(received);
    runtime.shutdown().await;
}

#[tokio::test]
async fn a_connection_that_locks_but_cannot_signal_refuses_only_the_signal() {
    let (runtime, device) = runtime(Some(RotationBox::new()), None);
    let error = runtime
        .with_session(
            &device.device_id,
            &rotation_owner("nosignal"),
            SessionOperationKind::Change,
            |access| async move { access.observe_rotation_lock_changes().await.map(|_| ()) },
        )
        .await
        .expect_err("A connection without a signal opened one");
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    runtime.shutdown().await;
}
