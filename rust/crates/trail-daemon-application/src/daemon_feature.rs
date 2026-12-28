//! What a part of the daemon that keeps devices busy owes to the daemon's life cycle.

use async_trait::async_trait;
use trail_base::{DeviceId, TrailResult};
use trail_device::DeviceDiscoverySnapshot;

/// A device about to stop, restart or be deleted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeviceTransition {
    pub device_id: DeviceId,
    /// `stop`, `restart` or `delete`.
    pub operation: &'static str,
    /// The Session restarts inside itself, so the screen streams and Session holds live through the
    /// reboot; what reads the guest is still let go.
    pub keeps_session: bool,
}

/// When a feature is put down while the daemon stops. The stages run in this order, and everything
/// of one stage at the same time.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum ShutdownStage {
    /// The microphone: its last events go on the timelines that close with the connections.
    Microphone,
    /// A simulator keeps its route after the daemon: one silent for an agent gets its sound back.
    SoundOutput,
    /// Every connection, recording, observation and companion.
    Connections,
    /// A live setup job stops; the tool's own cancel ladder needs more than one stage's time.
    PlatformSetup,
    NetworkTraffic,
    NetworkEvents,
    Camera,
}

impl ShutdownStage {
    pub const ALL: [Self; 7] = [
        Self::Microphone,
        Self::SoundOutput,
        Self::Connections,
        Self::PlatformSetup,
        Self::NetworkTraffic,
        Self::NetworkEvents,
        Self::Camera,
    ];

    pub const fn name(self) -> &'static str {
        match self {
            Self::Microphone => "microphone",
            Self::SoundOutput => "sound-output",
            Self::Connections => "connections",
            Self::PlatformSetup => "platform-setup",
            Self::NetworkTraffic => "network-traffic",
            Self::NetworkEvents => "network-events",
            Self::Camera => "camera",
        }
    }

    /// How many times the stage timeout this stage may take.
    pub const fn timeouts(self) -> u32 {
        match self {
            Self::PlatformSetup => 2,
            _ => 1,
        }
    }
}

/// A part of the daemon that keeps devices busy or holds something to put down: the network
/// traffic, the camera, the microphone, recordings, a location trip. The daemon tells each one when
/// a device is about to go and when it stops itself; each owns its own state.
#[async_trait]
pub trait DaemonFeature: Send + Sync {
    /// Work that survives its starting request and would be interrupted by automatic replacement.
    /// Called with admission closed to new requests. Only read local state here.
    fn blocks_retirement(&self) -> bool {
        false
    }

    /// Lets go of a device, at the same time as every other owner of it.
    async fn release_device(&self, _transition: &DeviceTransition) {}

    /// Runs once every owner let go, before the transition may finish. A failure calls it off.
    async fn settle_device(&self, _transition: &DeviceTransition) -> TrailResult<()> {
        Ok(())
    }

    /// The device list as it was just observed.
    async fn devices_observed(&self, _snapshot: &DeviceDiscoverySnapshot) {}

    /// A human took the device over from an agent.
    async fn yield_device(&self, _device_id: &DeviceId) {}

    fn shutdown_stage(&self) -> ShutdownStage {
        ShutdownStage::Connections
    }

    /// Puts down everything it holds. The daemon admits nothing any more.
    async fn shutdown(&self) {}
}
