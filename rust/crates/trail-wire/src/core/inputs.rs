//! What the daemon hands this crate that no domain crate defines: the results of its services,
//! described by the fields a response is written from.

use trail_application::ApplicationContextSnapshot;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceDescriptor, DeviceLockState, SafeDiagnostic,
};
use trail_runtime::{
    DevicePhysicalOrientation, DeviceUsage, ScreenTouchAuthor, SessionMutationReceipt,
    SessionPingReceipt, SessionSnapshot,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DaemonAdapterStatus {
    Ready,
    Degraded,
    Unavailable,
    /// Host toolchain absent; optional platform, never degradation.
    NotConfigured,
}

#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct DaemonAdapterDescriptor {
    pub adapter_id: String,
    pub namespace: DeviceNamespace,
    pub status: DaemonAdapterStatus,
    pub diagnostic: Option<SafeDiagnostic>,
}

impl DaemonAdapterDescriptor {
    pub fn new(
        adapter_id: impl Into<String>,
        namespace: DeviceNamespace,
        status: DaemonAdapterStatus,
        diagnostic: Option<SafeDiagnostic>,
    ) -> TrailResult<Self> {
        let adapter_id = adapter_id.into();
        if adapter_id.is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Daemon adapter ID must not be empty.",
            ));
        }
        Ok(Self {
            adapter_id,
            namespace,
            status,
            diagnostic,
        })
    }

    /// The same adapter reporting another status.
    #[must_use]
    pub fn projecting(
        &self,
        status: DaemonAdapterStatus,
        diagnostic: Option<SafeDiagnostic>,
    ) -> Self {
        Self {
            status,
            diagnostic,
            ..self.clone()
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct DaemonHealthSnapshot {
    pub daemon_boot_id: String,
    pub adapters: Vec<DaemonAdapterDescriptor>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct DaemonSessionProbeResult {
    /// Captured after the functional ping and while the finite owner still held its lease.
    pub session: SessionSnapshot,
    pub ping: SessionPingReceipt,
    pub released: bool,
    /// The device's lock as the Session knows it; `None` when the platform reports none.
    pub device_lock: Option<DeviceLockState>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct DaemonDeviceStartResult {
    pub device: DeviceDescriptor,
    pub reference: String,
    pub already_started: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct DaemonDeviceStopResult {
    pub device: DeviceDescriptor,
    pub reference: String,
    pub already_stopped: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct DaemonDeviceRestartResult {
    pub device: DeviceDescriptor,
    pub reference: String,
    pub was_stopped: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct DaemonApplicationContextResult {
    pub device_id: DeviceId,
    pub session_id: String,
    pub session_generation: u64,
    pub snapshot: ApplicationContextSnapshot,
}

#[derive(Debug, Clone, PartialEq)]
pub struct DeviceUsageClient {
    pub author: ScreenTouchAuthor,
    /// Holds a lease now; false during the grace after its last one.
    pub active: bool,
}

/// Who uses a device and how, as the device list shows it.
#[derive(Debug, Clone, PartialEq)]
pub struct DeviceUsageProjection {
    pub usage: DeviceUsage,
    pub clients: Vec<DeviceUsageClient>,
}

/// A client present on a device.
#[derive(Debug, Clone, PartialEq)]
pub struct DeviceDriverEntry {
    pub author: ScreenTouchAuthor,
    pub active: bool,
    /// When its presence began; stable while it is present.
    pub since_monotonic_nanoseconds: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SessionHoldReleaseReason {
    ClientRequest,
    Disconnected,
    Cancelled,
    DaemonShutdown,
    Invalidated,
}

#[derive(Debug, Clone, PartialEq)]
pub struct DeviceOrientationChange {
    pub device_id: DeviceId,
    pub receipt: SessionMutationReceipt,
    pub orientation: DevicePhysicalOrientation,
    pub duration_nanoseconds: u64,
}
