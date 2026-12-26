//! The simulator's sound in a recording.

use std::sync::Arc;

use trail_screen_recording::ScreenVideoSoundTrack;

use crate::audio::IosSimulatorAudioTap;

/// The simulator's sound, when the recording asked for it: the sink owns the file, the tap feeds
/// it.
pub struct RecorderAudio {
    pub(crate) sink: Arc<dyn ScreenVideoSoundTrack>,
    pub(crate) tap: IosSimulatorAudioTap,
}

impl RecorderAudio {
    pub fn new(sink: Arc<dyn ScreenVideoSoundTrack>) -> Self {
        Self { sink, tap: IosSimulatorAudioTap::new() }
    }
}
