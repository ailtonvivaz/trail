//! The intervals of a sound track where the recording has no sound to show.

use std::ops::Range;

use trail_runtime::ScreenAudioGap;

/// What the current PCM source owes. A sparse tap stays idle during silence; a packet stream must
/// supply its own samples.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ScreenAudioPcmSource {
    Sparse,
    Waiting,
    Received,
}

/// Confirmed intervals without a source or with discarded samples, in video time. A tap may be
/// quiet for any length of time, so a jump between packet timestamps is never evidence of loss.
#[derive(Debug, Clone)]
pub struct ScreenAudioLosses {
    sample_rate: u32,
    start_nanoseconds: u64,
    intervals: Vec<Range<u64>>,
    last_sample_end_frame: u64,
    interrupted_at: Option<u64>,
    resumed_at: Option<u64>,
    pcm_source: ScreenAudioPcmSource,
    discarded_samples: bool,
    first_omitted_start: Option<u64>,
}

impl ScreenAudioLosses {
    /// Keep the earliest 1,024 disjoint intervals. Never join across good audio to meet the limit.
    pub const LIMIT: usize = 1_024;

    pub fn new(sample_rate: u32) -> Self {
        Self::starting_at(sample_rate, 0)
    }

    /// Losses of a track whose first frame sits at `start_nanoseconds` of the video.
    pub fn starting_at(sample_rate: u32, start_nanoseconds: u64) -> Self {
        Self {
            sample_rate,
            start_nanoseconds,
            intervals: Vec::new(),
            last_sample_end_frame: 0,
            interrupted_at: None,
            resumed_at: None,
            pcm_source: ScreenAudioPcmSource::Sparse,
            discarded_samples: false,
            first_omitted_start: None,
        }
    }

    pub fn pcm_source(&self) -> ScreenAudioPcmSource {
        self.pcm_source
    }

    pub fn permits_silence_only(&self) -> bool {
        self.pcm_source == ScreenAudioPcmSource::Sparse && !self.discarded_samples
    }

    pub fn truncated(&self) -> bool {
        self.first_omitted_start.is_some()
    }

    pub fn expect_pcm(&mut self) {
        self.pcm_source = ScreenAudioPcmSource::Waiting;
    }

    /// Sample ranges use the track's presentation clock. Only source buffers reach this method.
    pub fn accepted(&mut self, frames: Range<u64>) {
        if self.resumed_at.is_some() {
            // The first packet can cover time before the new source was attached.
            self.end_interruption(self.offset(frames.start));
        }
        if self.pcm_source == ScreenAudioPcmSource::Waiting {
            self.pcm_source = ScreenAudioPcmSource::Received;
        }
        self.last_sample_end_frame = frames.end;
    }

    pub fn interrupt(&mut self, offset: u64) {
        if self.resumed_at.is_some() {
            self.end_interruption(offset);
        }
        self.interrupted_at.get_or_insert(offset);
    }

    pub fn resume(&mut self, offset: u64) {
        if self.interrupted_at.is_none() || self.resumed_at.is_some() {
            return;
        }
        self.resumed_at = Some(offset);
        if self.pcm_source == ScreenAudioPcmSource::Received {
            self.pcm_source = ScreenAudioPcmSource::Waiting;
        }
    }

    pub fn dropped(&mut self, frames: Range<u64>) {
        self.discarded_samples = true;
        self.record(self.offset(frames.start), self.offset(frames.end));
    }

    pub fn finish(&mut self, end: u64) -> Option<Vec<ScreenAudioGap>> {
        self.end_interruption(end);
        if self.first_omitted_start.is_some_and(|omitted| omitted >= end) {
            self.first_omitted_start = None;
        }
        if self.intervals.first().is_none_or(|first| first.start >= end) {
            return None;
        }
        Some(
            self.intervals
                .iter()
                .take_while(|interval| interval.start < end)
                .map(|interval| ScreenAudioGap {
                    start_nanoseconds: interval.start,
                    duration_nanoseconds: interval.end.min(end) - interval.start,
                })
                .collect(),
        )
    }

    fn offset(&self, frame: u64) -> u64 {
        let nanoseconds = u128::from(self.start_nanoseconds)
            + u128::from(frame) * 1_000_000_000 / u128::from(self.sample_rate.max(1));
        u64::try_from(nanoseconds).unwrap_or(u64::MAX)
    }

    fn end_interruption(&mut self, end: u64) {
        let Some(start) = self.interrupted_at else { return };
        // The outgoing source may still have delivered samples while it was detaching.
        let covered_through = self.offset(self.last_sample_end_frame);
        // A sparse tap can be quiet as soon as it attaches. A packet stream only recovers when
        // samples arrive, even if the replacement stream opens successfully.
        let until = match self.pcm_source {
            ScreenAudioPcmSource::Sparse => end.min(self.resumed_at.unwrap_or(end)),
            _ => end,
        };
        self.record(start.max(covered_through), until);
        self.interrupted_at = None;
        self.resumed_at = None;
    }

    fn record(&mut self, start: u64, end: u64) {
        if start >= end {
            return;
        }
        // A timed-out flush can discard queued buffers older than the packets already refused.
        let mut first = self.intervals.len();
        while first > 0 && self.intervals[first - 1].end >= start {
            first -= 1;
        }
        let mut next = first;
        let mut merged = start..end;
        while next < self.intervals.len() && self.intervals[next].start <= merged.end {
            let interval = &self.intervals[next];
            merged = merged.start.min(interval.start)..merged.end.max(interval.end);
            next += 1;
        }
        if first == next && self.intervals.len() == Self::LIMIT {
            let omitted = merged.start.max(self.intervals[Self::LIMIT - 1].start);
            self.first_omitted_start = Some(self.first_omitted_start.map_or(omitted, |known| known.min(omitted)));
            if first >= Self::LIMIT {
                return;
            }
            self.intervals.pop();
        }
        self.intervals.splice(first..next, [merged]);
    }
}
