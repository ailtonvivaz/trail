//! Measures the sound of a source that already encodes (the iPhone's AAC-ELD): decodes each unit to
//! PCM only to tell sound from silence; the file keeps the stream's own bytes.

use std::sync::{Arc, Mutex, PoisonError};

use trail_logging::LogValue;
use trail_runtime::ScreenVideoStillness;

use crate::LOG;
use crate::native::EldDecoder;
use crate::screen_audio_block::ScreenAudioEncodedUnit;

#[derive(Default)]
struct State {
    decoder: Option<EldDecoder>,
    failed: bool,
}

/// A unit that cannot be decoded counts as sound.
pub struct EncodedSoundMeter {
    stillness: Arc<ScreenVideoStillness>,
    state: Mutex<State>,
}

impl EncodedSoundMeter {
    pub fn new(stillness: Arc<ScreenVideoStillness>) -> Self {
        Self { stillness, state: Mutex::default() }
    }

    /// Measures `unit`, whose first frame is at `start_nanoseconds` on the video's clock.
    pub fn measure(&self, unit: &ScreenAudioEncodedUnit, start_nanoseconds: u64) {
        let duration = u64::from(unit.frames_per_packet.max(1)) * 1_000_000_000 / u64::from(unit.sample_rate.max(1));
        if !self.try_measure(unit, start_nanoseconds) {
            self.stillness.sound_unknown(start_nanoseconds..start_nanoseconds.saturating_add(duration));
        }
    }

    fn try_measure(&self, unit: &ScreenAudioEncodedUnit, start_nanoseconds: u64) -> bool {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        if state.failed {
            return false;
        }
        let current = state
            .decoder
            .take()
            .filter(|decoder| decoder.decodes(&unit.audio_specific_config, unit.sample_rate, unit.channels));
        let created = match current {
            Some(decoder) => Ok(decoder),
            None => {
                EldDecoder::new(&unit.audio_specific_config, unit.sample_rate, unit.channels, unit.frames_per_packet)
            }
        };
        let mut decoder = match created {
            Ok(decoder) => decoder,
            Err(error) => {
                state.failed = true;
                LOG.debug(
                    "Encoded sound cannot be measured; it counts as sound",
                    &[("cause", LogValue::error(&error))],
                );
                return false;
            }
        };
        match decoder.decode(&unit.payload, unit.frames_per_packet) {
            Ok(samples) => {
                state.decoder = Some(decoder);
                // No samples while the decoder still primes.
                if let Some(samples) = samples {
                    self.stillness.measure_sound(&samples, unit.channels as usize, unit.sample_rate, start_nanoseconds);
                }
                true
            }
            Err(error) => {
                // The next unit starts on a fresh decoder.
                LOG.debug("A sound unit did not decode; it counts as sound", &[("cause", LogValue::error(&error))]);
                false
            }
        }
    }
}
