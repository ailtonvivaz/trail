use std::fmt;
use std::sync::Arc;

/// What the heartbeat of a phone on the network reports.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IosPresenceEvent {
    /// The first Marco was answered: the phone serves this host.
    Alive { interval_seconds: i64 },
    /// The phone stopped answering (at most once per handle): `reason` is `timeout`, `sleepy`,
    /// `connection` or `refused`.
    Lost { reason: String, message: String },
}

/// One open heartbeat.
pub trait IosPresenceHandle: Send + Sync {
    /// Ends the heartbeat and returns once it stopped. Blocks; never called from the event callback.
    fn close(&self);
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IosDirectNetworkFailure {
    pub message: String,
}

impl IosDirectNetworkFailure {
    pub fn new(message: impl Into<String>) -> Self {
        Self { message: message.into() }
    }
}

impl fmt::Display for IosDirectNetworkFailure {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for IosDirectNetworkFailure {}

pub type IosPresenceCallback = Arc<dyn Fn(IosPresenceEvent) + Send + Sync>;

/// The device library's side of the direct Wi-Fi path (one runtime path). The library keeps where
/// each phone is (`set_endpoint`) and reaches it from there for every network call; `open_presence`
/// keeps the phone's heartbeat alive and is the signal that it is still there.
pub trait IosDirectNetworkTransport: Send + Sync {
    /// Registers (or replaces) where `udid` is on the network, with the pair record (the plist
    /// usbmuxd keeps).
    fn set_endpoint(&self, udid: &str, ip: &str, pair_record: &[u8]) -> Result<(), IosDirectNetworkFailure>;
    fn clear_endpoint(&self, udid: &str);
    /// Starts the heartbeat over the registered endpoint. `on_event` runs off the library's thread,
    /// in order, and must not block. Fails when `udid` has no endpoint.
    fn open_presence(
        &self,
        udid: &str,
        on_event: IosPresenceCallback,
    ) -> Result<Arc<dyn IosPresenceHandle>, IosDirectNetworkFailure>;
}
