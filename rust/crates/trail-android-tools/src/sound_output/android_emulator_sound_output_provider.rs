//! The Emulator is started without an output of its own (`AndroidEmulatorHostSound`) and sends its
//! sound over gRPC, which recordings also read: silence here never reaches them, and the device's
//! own volume is never touched.

use std::sync::Arc;

use async_trait::async_trait;
use trail_android::emulator::endpoint::{ControlEndpoint, endpoint_for_avd, process_is_alive};
use trail_android_control::{AndroidEmulatorConnection, AndroidEmulatorControlling};
use trail_android_emulator::{AndroidEmulatorHostSound, emulator_discovery_directory};
use trail_base::{DeviceId, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_tools::{PcmSoundOutputProvider, PcmSource, SoundOutputSupport, SoundOutputUnsupported, SoundPlayerFactory};

/// Whether the process was started with the entry (`NAME=value`) in its environment.
pub type ProcessEnvironmentReader = Box<dyn Fn(u32, &str) -> bool + Send + Sync>;

struct LiveEmulatorSound {
    /// What the environment of an Emulator this Trail started has.
    ownership: String,
    environment: ProcessEnvironmentReader,
}

fn endpoint(device_id: &DeviceId) -> Option<ControlEndpoint> {
    endpoint_for_avd(device_id.native_identifier(), &emulator_discovery_directory()?, &process_is_alive)
}

#[async_trait]
impl PcmSource for LiveEmulatorSound {
    fn support(&self, device_id: &DeviceId) -> SoundOutputSupport {
        if endpoint(device_id).is_none_or(|endpoint| (self.environment)(endpoint.process_id, &self.ownership)) {
            SoundOutputSupport::default()
        } else {
            SoundOutputSupport::unsupported(SoundOutputUnsupported::StartedOutsideTrail)
        }
    }

    async fn follow(
        &self,
        device_id: &DeviceId,
        hear: &(dyn for<'pcm> Fn(&'pcm [u8]) + Send + Sync),
    ) -> TrailResult<()> {
        let endpoint = endpoint(device_id).ok_or_else(|| {
            TrailError::new(TrailErrorCode::DeviceNotReady, "The emulator is still starting.").retryable(true)
        })?;
        let connection = AndroidEmulatorConnection::new(&endpoint)?;
        let mut packets = connection.audio_packets();
        let ended = loop {
            match packets.next().await {
                Ok(Some(packet)) => hear(&packet.pcm),
                Ok(None) => break Ok(()),
                Err(error) => break Err(error),
            }
        };
        connection.close().await;
        ended
    }
}

/// Plays and meters only Emulators started by this daemon.
pub fn emulator_sound_output(
    owner: &str,
    environment: ProcessEnvironmentReader,
    player: SoundPlayerFactory,
    clock: SharedClock,
) -> PcmSoundOutputProvider {
    let ownership = AndroidEmulatorHostSound::owned_by(owner);
    PcmSoundOutputProvider::new(Arc::new(LiveEmulatorSound { ownership, environment }), player, clock)
}
