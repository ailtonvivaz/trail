//! Finds a video's still stretches while it is recorded.

use std::ops::Range;
use std::sync::{Mutex, PoisonError};

use super::{ScreenVideoSound, ScreenVideoStretch};
use crate::video_timing::{SoundActivityMeter, StillStretches, VideoActivity};

#[derive(Debug, Default)]
struct State {
    picture: VideoActivity,
    sound: SoundActivityMeter,
}

/// Finds a video's still stretches while it is recorded: the recorder reports each picture that
/// differs from the one before, the sound writer each block of sound, and at the stop
/// `StillStretches` decides from those alone. Nothing is kept per frame; memory is bounded by the
/// video's length (`VideoActivity`).
///
/// A picture the recorder could not compare (a frame replaced while the encoder was busy, a copy
/// or decode that failed) is reported as a change, and sound that could not be measured as sound:
/// an edit never removes what the recorder did not see or hear.
///
/// Safe from any thread. Times are nanoseconds on the video's clock.
#[derive(Debug, Default)]
pub struct ScreenVideoStillness(Mutex<State>);

impl ScreenVideoStillness {
    pub fn new() -> Self {
        Self::default()
    }

    fn with<R>(&self, body: impl FnOnce(&mut State) -> R) -> R {
        body(&mut self.0.lock().unwrap_or_else(PoisonError::into_inner))
    }

    /// The picture at `nanoseconds` differs from the one before it (or nobody could tell).
    pub fn picture_changed(&self, nanoseconds: u64) {
        self.with(|s| s.picture.mark_at(nanoseconds));
    }

    /// Interleaved samples, full scale ±1, whose first frame is at `start_nanoseconds`.
    pub fn measure_sound(
        &self,
        samples: &[f32],
        channels: usize,
        sample_rate: u32,
        start_nanoseconds: u64,
    ) {
        self.with(|s| {
            s.sound
                .measure(samples, channels, sample_rate, start_nanoseconds)
        });
    }

    /// Interleaved 16-bit samples whose first frame is at `start_nanoseconds`.
    pub fn measure_sound_pcm16(
        &self,
        samples: &[i16],
        channels: usize,
        sample_rate: u32,
        start_nanoseconds: u64,
    ) {
        self.with(|s| {
            s.sound
                .measure_pcm16(samples, channels, sample_rate, start_nanoseconds)
        });
    }

    /// Sound that was recorded but could not be measured.
    pub fn sound_unknown(&self, range: Range<u64>) {
        self.with(|s| s.sound.mark_unknown(range));
    }

    /// The still stretches of the stopped video. `sound` is what the writer reported: time it lost
    /// counts as sound, and a loss list it had to cut short leaves no stretch to trust.
    pub fn stretches(
        &self,
        duration_nanoseconds: u64,
        sound: &ScreenVideoSound,
    ) -> Vec<ScreenVideoStretch> {
        self.with(|state| {
            let mut meter = state.sound.clone();
            if let ScreenVideoSound::Recorded(track) = sound {
                if track.gaps_truncated == Some(true) {
                    return Vec::new();
                }
                for gap in track.gaps.iter().flatten() {
                    let end = gap
                        .start_nanoseconds
                        .saturating_add(gap.duration_nanoseconds);
                    meter.mark_unknown(gap.start_nanoseconds..end);
                }
            }
            StillStretches::find(duration_nanoseconds, &state.picture, &meter.finish())
                .into_iter()
                .map(ScreenVideoStretch::from)
                .collect()
        })
    }
}
