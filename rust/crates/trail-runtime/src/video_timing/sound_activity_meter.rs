//! Tells sound from silence for `StillStretches`.

use std::ops::Range;

use super::VideoActivity;

/// Tells sound from silence for `StillStretches`: the peak of each `WINDOW` on the video's clock,
/// audible from `THRESHOLD` (about -50 dBFS), and each audible window widened by `SLACK` on both
/// sides so the first and last syllables of a voice are never at the edge of an edit.
///
/// The same meter reads sound as it is recorded and sound decoded from a file. Feed it in any
/// block size; windows are aligned on the video's clock, not on the blocks.
#[derive(Debug, Clone, Default)]
pub struct SoundActivityMeter {
    activity: VideoActivity,
    current: Option<u64>,
    peak: f32,
}

impl SoundActivityMeter {
    pub const WINDOW: u64 = 20_000_000;
    /// About -50 dBFS: quieter than speech or an interface sound, louder than dither and hiss.
    pub const THRESHOLD: f32 = 0.0032;
    pub const SLACK: u64 = 100_000_000;

    pub fn new() -> Self {
        Self::default()
    }

    pub fn activity(&self) -> &VideoActivity {
        &self.activity
    }

    /// Interleaved samples, full scale ±1, whose first frame is at `start_nanoseconds`.
    pub fn measure(
        &mut self,
        samples: &[f32],
        channels: usize,
        sample_rate: u32,
        start_nanoseconds: u64,
    ) {
        self.measure_levels(samples, channels, sample_rate, start_nanoseconds, |sample| {
            // A sample that is not a number cannot prove silence.
            if sample.is_finite() {
                sample.abs()
            } else {
                f32::INFINITY
            }
        });
    }

    /// Interleaved 16-bit samples whose first frame is at `start_nanoseconds`.
    pub fn measure_pcm16(
        &mut self,
        samples: &[i16],
        channels: usize,
        sample_rate: u32,
        start_nanoseconds: u64,
    ) {
        self.measure_levels(samples, channels, sample_rate, start_nanoseconds, |sample| {
            f32::from(sample.unsigned_abs()) / 32_768.0
        });
    }

    fn measure_levels<S: Copy>(
        &mut self,
        samples: &[S],
        channels: usize,
        sample_rate: u32,
        start_nanoseconds: u64,
        level_of: impl Fn(S) -> f32,
    ) {
        if channels == 0 || sample_rate == 0 {
            return;
        }
        for (frame, values) in samples.chunks_exact(channels).enumerate() {
            let level = values.iter().fold(0.0_f32, |l, &s| l.max(level_of(s)));
            let offset = frame as u64 * 1_000_000_000 / u64::from(sample_rate);
            self.observe(level, start_nanoseconds.saturating_add(offset));
        }
    }

    /// Time whose sound is unknown (the source could not deliver it) counts as sound: an edit
    /// never removes what nobody heard.
    pub fn mark_unknown(&mut self, range: Range<u64>) {
        self.activity.mark(Self::widened(range));
    }

    /// Closes the last window. Call once all sound was measured.
    pub fn finish(&mut self) -> VideoActivity {
        self.close();
        self.activity.clone()
    }

    fn observe(&mut self, level: f32, time: u64) {
        let window = time / Self::WINDOW;
        if Some(window) != self.current {
            self.close();
            self.current = Some(window);
        }
        self.peak = self.peak.max(level);
    }

    fn close(&mut self) {
        if let Some(current) = self.current
            && self.peak >= Self::THRESHOLD
        {
            let start = current * Self::WINDOW;
            self.activity
                .mark(Self::widened(start..start.saturating_add(Self::WINDOW)));
        }
        self.current = None;
        self.peak = 0.0;
    }

    fn widened(range: Range<u64>) -> Range<u64> {
        range.start.saturating_sub(Self::SLACK)..range.end.saturating_add(Self::SLACK)
    }
}
