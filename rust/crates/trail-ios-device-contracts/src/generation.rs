//! One Session generation on a physical iPhone: CoreDeviceProxy, userspace tunnel and RSD, bound to
//! the one transport it was opened on.

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::Capabilities;
use trail_device::{DeviceLockState, DeviceTransport};
use uuid::Uuid;

use crate::{
    IosDeviceButtonUsage, IosDeviceDigitizerPhase, IosDeviceDisplayInfo, IosDeviceInputEdge, IosDeviceInputFailure,
    IosDeviceMediaFailure, IosDeviceMediaStatus, IosDeviceOrientationRequest, IosDeviceOrientationState,
    IosDevicePanelPoint, IosDeviceScreenEdge, IosDeviceStream, IosDeviceStreamEventHandler, IosDeviceTouchContact,
    IosDeviceTouchPhase,
};

/// What a freshly opened generation reports: the transport it rides on, the RSD services the device
/// advertises over the tunnel and the lock state read right after the handshake.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosDeviceGenerationInfo {
    pub transport: DeviceTransport,
    pub rsd_port: i64,
    pub services: Vec<String>,
    pub lock_state: Option<DeviceLockState>,
}

/// Why a generation could not be opened or answered.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum IosDeviceGenerationFailure {
    /// No pairing record, or the device refused the pairing (trust dialog not answered).
    Untrusted(String),
    /// The device refused the developer session because it is locked.
    Locked(String),
    /// usbmuxd does not list the device over the requested transport.
    NotFound(String),
    /// The tunnel or the developer services are not reachable (dropped link, timeout).
    Unavailable(String),
    Other(String),
}

impl IosDeviceGenerationFailure {
    pub fn message(&self) -> &str {
        match self {
            Self::Untrusted(message)
            | Self::Locked(message)
            | Self::NotFound(message)
            | Self::Unavailable(message)
            | Self::Other(message) => message,
        }
    }
}

impl std::fmt::Display for IosDeviceGenerationFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.message())
    }
}

impl std::error::Error for IosDeviceGenerationFailure {}

/// What a live generation pushes, on its own thread, without being asked.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum IosDeviceGenerationEvent {
    /// The lock state may have changed: read `lock_state()` again.
    LockChanged,
    /// A round trip over the tunnel failed: the generation is dead (`is_alive` is `false`).
    TunnelLost,
    /// A best-effort step failed (the lock read, the lock-state subscription); for the debug log.
    Issue(String),
}

pub type IosDeviceGenerationEventHandler = Arc<dyn Fn(IosDeviceGenerationEvent) + Send + Sync>;

/// The open generation. The FFI sits behind this trait so the Session logic is tested with fakes.
#[async_trait]
pub trait IosDeviceGeneration: Capabilities {
    fn info(&self) -> &IosDeviceGenerationInfo;

    /// Functional round trip over the tunnel.
    async fn ping(&self) -> Result<(), IosDeviceGenerationFailure>;

    /// The lock state known now, without a device round trip; `None` when it could not be read.
    fn lock_state(&self) -> Option<DeviceLockState>;

    /// Whether no round trip over the tunnel has failed yet; read without a device round trip.
    fn is_alive(&self) -> bool;

    /// Reads what the iPhone's media server runs, without starting or stopping anything.
    async fn media_status(&self) -> Result<IosDeviceMediaStatus, IosDeviceMediaFailure>;

    /// Starts the VIDEO-ONLY screen stream for `client_session_id`. `timeout` is how long the device
    /// keeps the session when this daemon dies without stopping it. `events` is called from the
    /// generation's own thread until the stream's `close()` returns; it must not block.
    async fn open_stream(
        &self,
        client_session_id: Uuid,
        timeout: Duration,
        events: IosDeviceStreamEventHandler,
    ) -> Result<Arc<dyn IosDeviceStream>, IosDeviceMediaFailure>;

    /// Stops the streams of one client session (an orphan of an earlier daemon of ours), never any
    /// other session's. Fails when the stop is not confirmed.
    async fn stop_media_session(&self, client_session_id: Uuid) -> Result<(), IosDeviceMediaFailure>;

    /// The screen size and scale lockdown reports, read once per generation and cached.
    async fn display_info(&self) -> Result<IosDeviceDisplayInfo, IosDeviceGenerationFailure>;

    /// A PNG of the screen from the device's screen-capture service (no media session starts, so the
    /// microphone stays free).
    async fn capture_screenshot_png(&self) -> Result<Vec<u8>, IosDeviceMediaFailure>;

    /// One touch phase on the main touchscreen, returning after the HID send completed (no media
    /// session starts, so the microphone stays free). Returns the time since the report
    /// started writing, excluding queueing and connection setup.
    async fn touch(
        &self,
        phase: IosDeviceTouchPhase,
        point: IosDevicePanelPoint,
    ) -> Result<Duration, IosDeviceInputFailure>;

    /// One multi-touch HID frame (1...5 contacts) on the main touchscreen, returning after the HID
    /// send completed (no media session starts, so the microphone stays free).
    async fn send_touch_contacts(&self, contacts: &[IosDeviceTouchContact]) -> Result<(), IosDeviceInputFailure> {
        let _ = contacts;
        Err(IosDeviceInputFailure::Unavailable("Multi-touch is not supported by this generation.".into()))
    }

    /// One sample of a contact on Indigo's digitizer, marked with the screen edge it began on,
    /// returning after the send completed (no media session starts). This is the only way to make a
    /// system edge gesture (Home, App Switcher, Notification and Control Center): the touchscreen
    /// report carries no edge. Returns the same timing as `touch`.
    async fn digitizer(
        &self,
        phase: IosDeviceDigitizerPhase,
        point: IosDevicePanelPoint,
        edge: IosDeviceScreenEdge,
    ) -> Result<Duration, IosDeviceInputFailure>;

    /// One button edge through Indigo (Home, Lock, volume, Action), returning after the send
    /// completed.
    async fn button(&self, button: IosDeviceButtonUsage, edge: IosDeviceInputEdge)
    -> Result<(), IosDeviceInputFailure>;

    /// One keyboard key edge through Indigo (HID keyboard page usage).
    async fn key(&self, usage: u16, edge: IosDeviceInputEdge) -> Result<(), IosDeviceInputFailure>;

    /// One keyboard chord through the Universal Control virtual keyboard (HID keyboard page usages,
    /// modifiers first): the usages are pressed in order and released in reverse. This is the
    /// keyboard VoiceOver reads; Indigo's `key` is not. Blocks up to 5 s.
    async fn key_chord(&self, usages: &[u16]) -> Result<(), IosDeviceInputFailure> {
        let _ = usages;
        Err(IosDeviceInputFailure::Unavailable("Keyboard chords are not supported by this generation.".into()))
    }

    /// Reads the orientation, or turns the device 90 degrees first (`devicecontrol`).
    async fn orientation(
        &self,
        request: IosDeviceOrientationRequest,
    ) -> Result<IosDeviceOrientationState, IosDeviceInputFailure>;

    /// Closes the tunnel. Idempotent; no event is delivered after it returns.
    async fn close(&self);
}

/// Opens generations.
#[async_trait]
pub trait IosDeviceGenerationOpening: Send + Sync {
    /// Opens a generation over exactly `transport`. `events` is called from the generation's own
    /// thread until `close()` returns; it must not block.
    async fn open(
        &self,
        udid: &str,
        transport: DeviceTransport,
        events: IosDeviceGenerationEventHandler,
    ) -> Result<Arc<dyn IosDeviceGeneration>, IosDeviceGenerationFailure>;
}
