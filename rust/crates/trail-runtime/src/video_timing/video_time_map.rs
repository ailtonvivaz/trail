//! Reversible clocks shared by the recorder, the exporter and live playback. Only changes of speed
//! or position take space.

use std::ops::Range;

use serde::{Deserialize, Serialize};

use super::{StillStretchHandling, StillStretches};

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct VideoTimeEdit {
    pub source: Range<u64>,
    /// Empty for a cut. Its lower bound is the instant playback resumes.
    pub output: Range<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct VideoTimeMap {
    pub duration: u64,
    pub edits: Vec<VideoTimeEdit>,
}

impl VideoTimeMap {
    pub const ACCELERATION: u64 = 4;

    /// Intervals are already approved, ordered and disjoint. Treat malformed or missing metadata
    /// as a request to keep the whole recording.
    pub fn new(duration: u64, sections: &[Range<u64>], accelerated: bool) -> Self {
        let mut edits = Vec::new();
        let mut saved = 0;
        let mut cursor = 0;
        for source in sections {
            if !(source.start >= cursor && source.end >= source.start && source.end <= duration) {
                return Self {
                    duration,
                    edits: Vec::new(),
                };
            }
            cursor = source.end;
            let length = source.end - source.start;
            // A speed change must still have a distinct length in the millisecond contract.
            if length < if accelerated { Self::ACCELERATION } else { 1 } * 1_000_000 {
                continue;
            }
            let retained = if accelerated {
                1 + (length - 1) / Self::ACCELERATION
            } else {
                0
            };
            let at = source.start - saved;
            edits.push(VideoTimeEdit {
                source: source.clone(),
                output: at..at + retained,
            });
            saved += length - retained;
        }
        Self { duration, edits }
    }

    /// The time map that treats the video's still stretches as `handling` says.
    pub fn for_still_stretches(
        duration: u64,
        still_stretches: &[Range<u64>],
        handling: StillStretchHandling,
    ) -> Self {
        match handling {
            StillStretchHandling::Keep => Self::new(duration, &[], false),
            StillStretchHandling::Skip => {
                Self::new(duration, &StillStretches::editable(still_stretches), false)
            }
        }
    }

    pub fn output_duration(&self) -> u64 {
        match self.edits.last() {
            Some(last) => last.output.end + (self.duration - last.source.end),
            None => self.duration,
        }
    }

    /// A removed source instant has no exported picture. At 4x, four adjacent nanoseconds share
    /// one output nanosecond. The source endpoint maps to the output endpoint.
    pub fn output_time(&self, source: u64) -> Option<u64> {
        if source > self.duration {
            return None;
        }
        let Some(edit) = self.last_edit(source, |e| &e.source) else {
            return Some(source);
        };
        if source < edit.source.end {
            return (!edit.output.is_empty())
                .then(|| edit.output.start + (source - edit.source.start) / Self::ACCELERATION);
        }
        Some(edit.output.end + (source - edit.source.end))
    }

    /// At a cut, select the picture after the cut. During acceleration, select the first source
    /// instant represented by this output nanosecond.
    pub fn source_time(&self, output: u64) -> Option<u64> {
        if output > self.output_duration() {
            return None;
        }
        let Some(edit) = self.last_edit(output, |e| &e.output) else {
            return Some(output);
        };
        if output < edit.output.end {
            return Some(edit.source.start + (output - edit.output.start) * Self::ACCELERATION);
        }
        Some(edit.source.end + (output - edit.output.end))
    }

    fn last_edit(
        &self,
        time: u64,
        clock: impl Fn(&VideoTimeEdit) -> &Range<u64>,
    ) -> Option<&VideoTimeEdit> {
        let after = self.edits.partition_point(|e| clock(e).start <= time);
        after.checked_sub(1).map(|i| &self.edits[i])
    }
}
