//! The least every device connection does.

use async_trait::async_trait;
use trail_base::{Capabilities, TrailResult};

use super::{SessionClientKind, SessionTeardownReport};

/// A connection to a device for one Session generation. What a platform can do beyond this is a
/// trait of its own that the connection offers (`Capabilities::offer_capabilities`).
#[async_trait]
pub trait DeviceSessionConnection: Capabilities {
    async fn ping(&self) -> TrailResult<()>;

    async fn confirm_lease_readiness(&self) -> TrailResult<()> {
        self.ping().await
    }

    async fn shutdown(&self) -> SessionTeardownReport;
}

/// A connection that puts back device state Trail changed on the user's behalf (a screen reader it
/// turned on) when the daemon stops. A Session that only retires for idleness keeps it: the next
/// acquisition finds the device as it was left.
#[async_trait]
pub trait RuntimeShutdownPreparingConnection: DeviceSessionConnection {
    /// Best effort and bounded by the connection itself; failures are logged, never returned.
    async fn prepare_for_runtime_shutdown(&self);
}

pub trait SessionClientKindRunner {
    /// Owners that read the perception tree and act on its elements, so a probe from them gets the
    /// full functional round-trip (on Android that is the Runner; the iOS ping proves the host and
    /// never starts a Runner). The Desktop and Trail Remote only need the lease fence.
    fn drives_runner(&self) -> bool;
}

impl SessionClientKindRunner for SessionClientKind {
    fn drives_runner(&self) -> bool {
        match self {
            Self::Cli | Self::Mcp => true,
            Self::Desktop | Self::Remote | Self::Test | Self::Unknown | Self::Daemon => false,
        }
    }
}
