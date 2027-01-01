use std::collections::BTreeMap;
use std::sync::Arc;

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, EventStream, TrailResult};

use super::{
    SoundOutputActivity, SoundOutputDestination, SoundOutputDevice, SoundOutputPreference, SoundOutputRoute,
    SoundOutputSupport,
};

/// Something that plays 48 kHz stereo signed 16-bit PCM on the host.
pub trait SoundPlaying: Send + Sync {
    fn play(&self, pcm: &[u8]);
    /// Nothing plays after it returns.
    fn stop(&self);
}

/// Opens an output by its ID; `None` is the host's current one.
pub type SoundPlayerFactory = Box<dyn Fn(Option<&str>) -> Arc<dyn SoundPlaying> + Send + Sync>;

impl SoundOutputDestination {
    /// No host output is opened for a silent device. The recording still sees its samples.
    pub fn player(&self, make: &SoundPlayerFactory) -> Option<Arc<dyn SoundPlaying>> {
        match self {
            Self::Original | Self::System => Some(make(None)),
            Self::Device { id } => Some(make(Some(id))),
            Self::Silent => None,
        }
    }
}

/// A platform's way of routing and measuring a device's sound.
#[async_trait]
pub trait SoundOutputProvider: Send + Sync {
    async fn support(&self, device_id: &DeviceId) -> SoundOutputSupport;

    /// Sends the device's sound to `destination`. `route` is what Trail had replaced on this device,
    /// if anything; returns what it has replaced now, `None` when nothing of Trail's is left on the
    /// device.
    async fn apply(
        &self,
        destination: &SoundOutputDestination,
        route: Option<&SoundOutputRoute>,
        device_id: &DeviceId,
    ) -> TrailResult<Option<SoundOutputRoute>>;

    /// What the device plays: the current reading at once, then the next ones until the stream is
    /// dropped.
    fn activity(&self, device_id: &DeviceId) -> EventStream<SoundOutputActivity>;

    /// The device stopped: nothing of it is left to play.
    async fn stopped(&self, device_id: &DeviceId);
}

/// The host's audio outputs, without Trail's own.
pub trait HostSoundOutputs: Send + Sync {
    fn outputs(&self) -> Vec<SoundOutputDevice> {
        Vec::new()
    }

    fn default_output(&self) -> Option<String> {
        None
    }

    /// Signals each change of either.
    fn changes(&self) -> Option<EventStream<()>> {
        None
    }

    /// Takes a shared output for this host from whatever device plays on it. A simulator that starts
    /// to play there does not, and nobody hears it.
    fn claim(&self, _output: &str) {}
}

/// A host whose outputs Trail does not list.
pub struct NoHostSoundOutputs;

impl HostSoundOutputs for NoHostSoundOutputs {}

/// What the controller keeps on disk for a device.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct SavedSoundOutput {
    pub preference: SoundOutputPreference,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub route: Option<SoundOutputRoute>,
}

/// Every device's saved output, by device ID.
pub type SavedSoundOutputs = BTreeMap<String, SavedSoundOutput>;

pub trait SoundOutputStore: Send + Sync {
    fn load(&self) -> TrailResult<SavedSoundOutputs>;
    fn save(&self, outputs: &SavedSoundOutputs) -> TrailResult<()>;
}
