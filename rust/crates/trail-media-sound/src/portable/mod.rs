//! The sound file and the video reads without Apple's frameworks, with the same types as `native`.
//! Sources here send PCM; only an iPhone, which needs a Mac, sends sound it encoded.

mod audio_file;
mod media_reader;
mod pcm_converter;

use std::fmt;
use std::sync::LazyLock;
use std::time::Instant;

pub(crate) use audio_file::{AudioFile, AudioFileCloser, AudioFormat, AudioSample, CloseOutcome};
#[cfg(test)]
pub(crate) use media_reader::duration_seconds;
pub(crate) use media_reader::{EldDecoder, Picture, SoundChunk, read_pictures, read_sound};
pub(crate) use pcm_converter::PcmConverter;

/// Why the sound could not be encoded, decoded or written.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SoundError(String);

impl SoundError {
    pub fn new(description: impl Into<String>) -> Self {
        Self(description.into())
    }

    fn of(error: impl fmt::Display) -> Self {
        Self(error.to_string())
    }
}

impl fmt::Display for SoundError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.0)
    }
}

impl std::error::Error for SoundError {}

/// The process's own monotonic clock: every stamp compared with it is taken from it.
pub(crate) fn uptime_nanoseconds() -> u64 {
    static START: LazyLock<Instant> = LazyLock::new(Instant::now);
    // Not zero, so a stamp shortly before the first reading is not cut at the clock's beginning.
    const BEGINNING: u64 = 1_000_000_000_000;
    let elapsed = START.elapsed().as_nanos();
    BEGINNING.saturating_add(u64::try_from(elapsed).unwrap_or(u64::MAX))
}
