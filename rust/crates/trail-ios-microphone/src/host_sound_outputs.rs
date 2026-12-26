use std::collections::HashSet;
use std::time::Duration;

use objc2_core_audio::kAudioHardwarePropertyDefaultOutputDevice;
use trail_base::EventStream;
use trail_logging::LogValue;
use trail_tools::{HostSoundOutputs, SoundOutputDevice};

use crate::host_microphone_capture::device_changes;
use crate::{HostSoundPlayer, LOG, native};

/// Half a second of 48 kHz stereo signed 16-bit PCM.
const CLAIM_BYTES: usize = 48_000 * 4 / 2;
/// How long the output stays open to claim it.
const CLAIM_TIME: Duration = Duration::from_secs(1);

/// The Mac's outputs as macOS names them, without `excluded` IDs.
pub struct MacHostSoundOutputs {
    excluded: HashSet<String>,
}

impl MacHostSoundOutputs {
    pub fn excluding(excluded: impl IntoIterator<Item = String>) -> Self {
        Self { excluded: excluded.into_iter().collect() }
    }
}

impl HostSoundOutputs for MacHostSoundOutputs {
    fn outputs(&self) -> Vec<SoundOutputDevice> {
        native::audio_devices()
            .into_iter()
            .filter(|device| native::has_output(*device))
            .filter_map(|device| {
                let id = native::device_uid(device).filter(|id| !self.excluded.contains(id))?;
                let name = native::device_name(device).unwrap_or_else(|| id.clone());
                Some(SoundOutputDevice { id, name, is_shared: native::is_bluetooth(device) })
            })
            .collect()
    }

    fn default_output(&self) -> Option<String> {
        match native::default_output_device() {
            Ok(device) => device.and_then(native::device_uid),
            Err(status) => {
                LOG.debug("Could not read the Mac's default output", &[("status", LogValue::public(status))]);
                None
            }
        }
    }

    fn changes(&self) -> Option<EventStream<()>> {
        Some(device_changes(kAudioHardwarePropertyDefaultOutputDevice))
    }

    fn claim(&self, output: &str) {
        // macOS gives this Mac the headphones when one of its own processes plays on them, silence
        // included.
        let player = HostSoundPlayer::new(Some(output.to_owned()));
        player.play(&vec![0; CLAIM_BYTES]);
        let stops = std::thread::Builder::new().name("trail-sound-claim".to_owned()).spawn(move || {
            std::thread::sleep(CLAIM_TIME);
            player.stop();
        });
        if let Err(error) = stops {
            LOG.debug("Could not claim a shared sound output", &[("error", LogValue::error(&error))]);
        }
    }
}
