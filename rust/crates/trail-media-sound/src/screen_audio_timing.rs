//! The clocks of a recording's sound, and the silence that keeps a track on them.

pub use trail_android_stream::ScreenAudioDeviceClockAnchor;

use crate::native;

/// The host's uptime clock in nanoseconds (not counting sleep), the clock device audio sources
/// stamp their blocks with.
pub struct ScreenAudioHostTime;

impl ScreenAudioHostTime {
    pub fn now() -> u64 {
        native::uptime_nanoseconds()
    }

    /// Mach ticks (a CoreMedia host time, an `AudioTimeStamp`) as nanoseconds.
    #[cfg(target_os = "macos")]
    pub fn nanoseconds(mach_ticks: u64) -> u64 {
        native::mach_nanoseconds(mach_ticks)
    }
}

/// Converts a host-uptime stamp to the recording's own clock.
///
/// The recording clock may count time the host uptime does not (the Mac's sleep), so the two differ
/// by an offset. The offset is read once per block, with both clocks sampled together (`now_host`
/// and `now_recording`), which keeps a sleep between two blocks out of the conversion.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ScreenAudioClockMap {
    /// The recording's zero on the runtime clock.
    pub zero_nanoseconds: u64,
}

impl ScreenAudioClockMap {
    pub fn new(zero_nanoseconds: u64) -> Self {
        Self { zero_nanoseconds }
    }

    /// Nanoseconds from the recording's start to the stamped instant; zero before the start.
    pub fn offset(&self, host_nanoseconds: u64, now_host_nanoseconds: u64, now_recording_nanoseconds: u64) -> u64 {
        // Signed, wide arithmetic: the stamp is usually slightly in the past of `now`.
        let runtime =
            i128::from(host_nanoseconds) + i128::from(now_recording_nanoseconds) - i128::from(now_host_nanoseconds);
        let offset = runtime - i128::from(self.zero_nanoseconds);
        u64::try_from(offset.max(0)).unwrap_or(u64::MAX)
    }
}

/// Keeps a PCM track continuous on the recording's clock: tells how many frames of silence go
/// before a block that starts later than the samples written so far, and how many pad the end up to
/// the video's.
///
/// A simulator tap does not call back while nothing plays, so silence is a gap in time, not a block
/// of zeros.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ScreenAudioGapPlanner {
    sample_rate: u32,
    tolerance_nanoseconds: u64,
    frames_written: u64,
}

impl ScreenAudioGapPlanner {
    /// A block starting later than this past the expected next sample opens a gap; jitter below it
    /// is not one. Small on purpose: the sources stamp blocks sample-accurately, and every unfilled
    /// gap below the tolerance moves the rest of the track earlier for good.
    pub const DEFAULT_TOLERANCE_NANOSECONDS: u64 = 2_000_000;

    pub fn new(sample_rate: u32) -> Self {
        Self { sample_rate, tolerance_nanoseconds: Self::DEFAULT_TOLERANCE_NANOSECONDS, frames_written: 0 }
    }

    pub fn frames_written(&self) -> u64 {
        self.frames_written
    }

    /// Where the next sample would sit, in nanoseconds from the track's start.
    pub fn expected_next_nanoseconds(&self) -> u64 {
        Self::nanoseconds(self.frames_written, self.sample_rate)
    }

    /// Silence frames to write before a block whose first sample is at `block_offset_nanoseconds`.
    pub fn silence_frames(&self, block_offset_nanoseconds: u64) -> u64 {
        let expected = self.expected_next_nanoseconds();
        match block_offset_nanoseconds.checked_sub(expected) {
            Some(gap) if gap > self.tolerance_nanoseconds => Self::frames(gap, self.sample_rate),
            _ => 0,
        }
    }

    /// Silence frames that bring the track up to `end_offset_nanoseconds` (zero when it is already
    /// there).
    pub fn padding_frames(&self, end_offset_nanoseconds: u64) -> u64 {
        let expected = self.expected_next_nanoseconds();
        match end_offset_nanoseconds.checked_sub(expected) {
            Some(gap) if gap > 0 => Self::frames(gap, self.sample_rate),
            _ => 0,
        }
    }

    pub fn did_write(&mut self, frames: u64) {
        self.frames_written += frames;
    }

    pub fn nanoseconds(frames: u64, sample_rate: u32) -> u64 {
        if frames == 0 || sample_rate == 0 {
            return 0;
        }
        let nanoseconds = u128::from(frames) * 1_000_000_000 / u128::from(sample_rate);
        u64::try_from(nanoseconds).unwrap_or(u64::MAX)
    }

    pub fn frames(nanoseconds: u64, sample_rate: u32) -> u64 {
        if sample_rate == 0 {
            return 0;
        }
        match nanoseconds.checked_mul(u64::from(sample_rate)) {
            Some(product) => product.saturating_add(500_000_000) / 1_000_000_000,
            None => i64::MAX as u64,
        }
    }
}
