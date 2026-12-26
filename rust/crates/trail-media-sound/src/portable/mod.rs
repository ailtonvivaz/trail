//! The sound file and the video reads without Apple's frameworks, with the same types as `native`.
//! Emulators and Android phones send PCM. An iPhone sends sound it encoded: it is kept as it comes,
//! and not decoded here.

mod audio_file;
mod media_reader;
mod pcm_converter;

use std::fmt;
#[cfg(not(any(target_os = "linux", windows)))]
use std::sync::LazyLock;
#[cfg(not(any(target_os = "linux", windows)))]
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

/// The host's uptime clock, which the library that talks to an iPhone stamps its sound with.
#[cfg(target_os = "linux")]
pub(crate) fn uptime_nanoseconds() -> u64 {
    let now = rustix::time::clock_gettime(rustix::time::ClockId::Monotonic);
    u64::try_from(i128::from(now.tv_sec) * 1_000_000_000 + i128::from(now.tv_nsec)).unwrap_or(0)
}

/// The same clock, on Windows.
#[cfg(windows)]
pub(crate) fn uptime_nanoseconds() -> u64 {
    trail_windows::uptime_nanoseconds()
}

/// The process's own monotonic clock: every stamp compared with it is taken from it.
#[cfg(not(any(target_os = "linux", windows)))]
pub(crate) fn uptime_nanoseconds() -> u64 {
    static START: LazyLock<Instant> = LazyLock::new(Instant::now);
    // Not zero, so a stamp shortly before the first reading is not cut at the clock's beginning.
    const BEGINNING: u64 = 1_000_000_000_000;
    let elapsed = START.elapsed().as_nanos();
    BEGINNING.saturating_add(u64::try_from(elapsed).unwrap_or(u64::MAX))
}
