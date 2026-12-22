//! What the daemon needs from a platform provider. One adapter per device namespace; the daemon
//! routes each device to the adapter registered for its namespace.

use std::sync::Arc;
use trail_api::{AdapterHealth, DeviceDescriptor, TrailError};

/// Result of a device listing: devices plus safe diagnostics for whatever could not be read.
#[derive(Debug, Default, Clone)]
pub struct DeviceListing {
    pub devices: Vec<DeviceDescriptor>,
    pub diagnostics: Vec<trail_api::SafeDiagnostic>,
    /// The host toolchain for this platform is missing (`notConfigured`), and why.
    pub not_configured: Option<trail_api::HostPlatformSetupReason>,
}

#[async_trait::async_trait]
pub trait DeviceAdapter: Send + Sync {
    fn adapter_id(&self) -> &'static str;
    /// The device id namespace this adapter owns (`android-emulator`, ...).
    fn namespace(&self) -> &'static str;
    fn platform(&self) -> trail_api::DevicePlatform;
    async fn health(&self) -> AdapterHealth;
    async fn devices(&self) -> DeviceListing;
    async fn start(&self, device_id: &str, cold_boot: bool) -> Result<(), TrailError>;
    async fn stop(&self, device_id: &str) -> Result<(), TrailError>;
    /// Opens (or returns the warm) session for a started device.
    async fn session(&self, device_id: &str) -> Result<Arc<dyn DeviceSession>, TrailError>;
}

/// A ready connection to one started device. Calls for one device are serialized by the daemon's
/// session queue, so an implementation sees one operation at a time.
#[async_trait::async_trait]
pub trait DeviceSession: Send + Sync {
    fn session_id(&self) -> &str;
    fn generation(&self) -> i64;
    async fn screenshot_png(&self) -> Result<Vec<u8>, TrailError>;
    async fn perception(&self, request: &trail_api::PerceptionSnapshotRequest)
    -> Result<trail_api::PerceptionSnapshotResponse, TrailError>;
    async fn perform(&self, request: &trail_api::InputActionRequest) -> Result<trail_api::InputActionResponse, TrailError>;
    async fn screen_info(&self) -> Result<trail_api::ScreenInfoResponse, TrailError>;
}
