//! A Session reports its device's lock and lock changes, and an operation the lock refuses says
//! how to get past it.

use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_base::{
    Buffering, Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, EventStream, TrailError, TrailErrorCode,
    TrailResult, event_stream,
};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceDiscoveryProvider, DeviceLockChangeObserving, DeviceLockConnection,
    DeviceLockErrors, DeviceLockState, DeviceObservedState,
};
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, SessionClientKind, SessionOperationKind,
    SessionSetupFailure, SessionTeardownReport,
};
use trail_session::{RuntimePolicy, SessionAdapter};

use crate::devices::support::{owner, runtime_with};

fn device() -> DeviceDescriptor {
    let id = DeviceId::new(DeviceNamespace::AndroidEmulator, "lock-state").unwrap();
    let mut init = DeviceDescriptorInit::new(id, "Lock State Device", "Fake", DeviceObservedState::Started, 1);
    init.boot_identity = Some("boot-lock-state".to_owned());
    DeviceDescriptor::new(init).unwrap()
}

fn lock_owner(suffix: &str) -> trail_runtime::SessionOwnerRequest {
    owner(SessionClientKind::Test, &format!("lock-state-{suffix}"), "lock.state", &format!("correlation-{suffix}"))
}

/// The lock state the connection reports, which the test changes under it.
#[derive(Clone)]
struct LockStateBox(Arc<Mutex<DeviceLockState>>);

impl LockStateBox {
    fn new(state: DeviceLockState) -> Self {
        Self(Arc::new(Mutex::new(state)))
    }

    fn value(&self) -> DeviceLockState {
        *self.0.lock().unwrap()
    }

    fn set(&self, state: DeviceLockState) {
        *self.0.lock().unwrap() = state;
    }
}

/// Reports a lock; signals its changes when it was given a stream.
struct LockingConnection {
    lock: LockStateBox,
    changes: Mutex<Option<EventStream<()>>>,
    signals: bool,
}

impl Capabilities for LockingConnection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn DeviceLockConnection>(|| self.clone());
        if self.signals {
            request.offer::<dyn DeviceLockChangeObserving>(|| self.clone());
        }
    }
}

#[async_trait]
impl DeviceSessionConnection for LockingConnection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }
}

#[async_trait]
impl DeviceLockConnection for LockingConnection {
    async fn device_lock_state(&self) -> DeviceLockState {
        self.lock.value()
    }
}

#[async_trait]
impl DeviceLockChangeObserving for LockingConnection {
    async fn device_lock_changes(&self) -> TrailResult<EventStream<()>> {
        self.changes
            .lock()
            .unwrap()
            .take()
            .ok_or_else(|| TrailError::new(TrailErrorCode::Internal, "The lock signal was already taken."))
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

struct LockStateAdapter {
    device: DeviceDescriptor,
    lock: LockStateBox,
    reports_lock: bool,
    /// When set, the connection also signals lock changes on this stream.
    signal: Mutex<Option<EventStream<()>>>,
}

impl LockStateAdapter {
    fn new(device: DeviceDescriptor, lock: LockStateBox, reports_lock: bool, signal: Option<EventStream<()>>) -> Self {
        Self { device, lock, reports_lock, signal: Mutex::new(signal) }
    }
}

impl Capabilities for LockStateAdapter {}

#[async_trait]
impl DeviceDiscoveryProvider for LockStateAdapter {
    fn adapter_id(&self) -> String {
        "lock-state-adapter".to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(vec![self.device.clone()])
    }
}

#[async_trait]
impl SessionAdapter for LockStateAdapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::AndroidEmulator
    }

    async fn resolve_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        if *device_id != self.device.device_id {
            return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "Unexpected lock state device."));
        }
        Ok(self.device.clone())
    }

    async fn create_session(
        &self,
        _device: &DeviceDescriptor,
        _token: &GenerationToken,
        _policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        if !self.reports_lock {
            return Ok(Arc::new(PlainConnection));
        }
        let signal = self.signal.lock().unwrap().take();
        let signals = signal.is_some();
        Ok(Arc::new(LockingConnection { lock: self.lock.clone(), changes: Mutex::new(signal), signals }))
    }

    async fn recover_session_absence(&self, _device_id: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        Vec::new()
    }
}

#[tokio::test]
async fn a_session_reports_its_devices_lock_as_the_connection_knows_it_without_retiring() {
    let lock = LockStateBox::new(DeviceLockState::Locked);
    let device = device();
    let adapter = Arc::new(LockStateAdapter::new(device.clone(), lock.clone(), true, None));
    let runtime = runtime_with(vec![adapter], 0).unwrap().runtime;
    let states = runtime
        .with_session(&device.device_id, &lock_owner("read"), SessionOperationKind::Change, |access| {
            let lock = lock.clone();
            async move {
                let locked = access.device_lock_state().await?;
                lock.set(DeviceLockState::Unlocked);
                let unlocked = access.device_lock_state().await?;
                // The Session answered its ping throughout: a locked device is not a failed one.
                access.ping().await?;
                Ok(vec![locked, unlocked])
            }
        })
        .await
        .unwrap();
    assert_eq!(states, [Some(DeviceLockState::Locked), Some(DeviceLockState::Unlocked)]);
    runtime.shutdown().await;
}

#[tokio::test]
async fn a_platform_without_a_lock_reports_none() {
    let device = device();
    let adapter =
        Arc::new(LockStateAdapter::new(device.clone(), LockStateBox::new(DeviceLockState::Locked), false, None));
    let runtime = runtime_with(vec![adapter], 0).unwrap().runtime;
    let state = runtime
        .with_session(&device.device_id, &lock_owner("none"), SessionOperationKind::Change, |access| async move {
            access.device_lock_state().await
        })
        .await
        .unwrap();
    assert_eq!(state, None);
    runtime.shutdown().await;
}

#[tokio::test]
async fn a_session_exposes_its_connections_lock_change_signal() {
    let device = device();
    let (signal, changes) = event_stream(Buffering::Unbounded);
    let adapter = Arc::new(LockStateAdapter::new(
        device.clone(),
        LockStateBox::new(DeviceLockState::Locked),
        true,
        Some(changes),
    ));
    let runtime = runtime_with(vec![adapter], 0).unwrap().runtime;
    let received = runtime
        .with_session(&device.device_id, &lock_owner("signal"), SessionOperationKind::Change, |access| {
            let signal = signal.clone();
            async move {
                let mut stream = access.observe_device_lock_changes().await?;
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
async fn a_connection_without_a_lock_change_signal_refuses_it_as_capability_unavailable() {
    let device = device();
    // It reports a lock but cannot signal its changes.
    let adapter =
        Arc::new(LockStateAdapter::new(device.clone(), LockStateBox::new(DeviceLockState::Locked), true, None));
    let runtime = runtime_with(vec![adapter], 0).unwrap().runtime;
    let error = runtime
        .with_session(&device.device_id, &lock_owner("refused"), SessionOperationKind::Change, |access| async move {
            access.observe_device_lock_changes().await.map(|_| ())
        })
        .await
        .unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    runtime.shutdown().await;
}

#[test]
fn an_operation_refused_by_the_lock_is_retryable_and_says_to_unlock() {
    let error = TrailError::device_locked("perception");
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    assert!(error.retryable);
    assert_eq!(error.detail_value("reason"), Some("device_locked"));
    assert!(error.message.contains("unlock"));
}
