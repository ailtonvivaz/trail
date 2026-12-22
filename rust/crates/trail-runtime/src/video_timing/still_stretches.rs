//! The one rule for the parts of a video where nothing happens.

use std::ops::Range;

/// The one rule for the parts of a video where nothing happens: the picture does not change and
/// the sound is silent for at least `MINIMUM_DURATION`. It reads only the video and its sound, so
/// it holds for any video: one being recorded, one recorded before, one brought from elsewhere.
pub struct StillStretches;

impl StillStretches {
    /// The shortest still stretch an edit touches.
    pub const MINIMUM_DURATION: u64 = 2_000_000_000;
    /// Kept at each end of a stretch, so the edit shows a short pause instead of a jump.
    pub const MARGIN: u64 = 500_000_000;

    /// The stretches of at least `MINIMUM_DURATION` inside `0..duration` where neither the picture
    /// nor the sound shows activity, in order.
    pub fn find(duration: u64, picture: &VideoActivity, sound: &VideoActivity) -> Vec<Range<u64>> {
        let mut union = VideoActivity::new();
        for span in picture.spans().iter().chain(sound.spans()) {
            if span.start <= duration {
                union.mark(span.start..span.end.min(duration));
            }
        }
        let mut stretches = Vec::new();
        let mut cursor = 0;
        for span in union.spans() {
            if span.start >= cursor && span.start - cursor >= Self::MINIMUM_DURATION {
                stretches.push(cursor..span.start);
            }
            cursor = cursor.max(span.end);
        }
        if duration >= cursor && duration - cursor >= Self::MINIMUM_DURATION {
            stretches.push(cursor..duration);
        }
        stretches
    }

    /// `stretches` less the time nobody saw (the device was lost, the picture only held): what is
    /// left of each stretch, where it still lasts `MINIMUM_DURATION`.
    pub fn excluding(unknown: &[Range<u64>], stretches: &[Range<u64>]) -> Vec<Range<u64>> {
        let mut pieces = stretches.to_vec();
        for gap in unknown.iter().filter(|g| !g.is_empty()) {
            pieces = pieces
                .into_iter()
                .flat_map(|piece| {
                    if !(gap.start < piece.end && gap.end > piece.start) {
                        return vec![piece];
                    }
                    [
                        piece.start..piece.start.max(gap.start),
                        piece.end.min(gap.end)..piece.end,
                    ]
                    .into_iter()
                    .filter(|p| !p.is_empty())
                    .collect()
                })
                .collect();
        }
        pieces.retain(|p| p.end - p.start >= Self::MINIMUM_DURATION);
        pieces
    }

    /// What an edit removes or speeds up: each stretch less `MARGIN` at both ends. A stretch
    /// shorter than `MINIMUM_DURATION` is left alone.
    pub fn editable(stretches: &[Range<u64>]) -> Vec<Range<u64>> {
        stretches
            .iter()
            .filter_map(|stretch| {
                let length = stretch.end - stretch.start;
                (length >= Self::MINIMUM_DURATION && length > 2 * Self::MARGIN)
                    .then(|| stretch.start + Self::MARGIN..stretch.end - Self::MARGIN)
            })
            .collect()
    }
}

/// What an export does with the still stretches of a video.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum StillStretchHandling {
    /// Removes each stretch, keeping its margins.
    Skip,
    /// Plays the whole video at its own pace.
    Keep,
}

impl StillStretchHandling {
    pub const ALL: [Self; 2] = [Self::Skip, Self::Keep];
}

/// The moments a video shows activity (the picture changing, or sound), as spans on the video's
/// clock. Spans closer than `StillStretches::MINIMUM_DURATION` are joined: the gap between them can
/// never hold a still stretch. So memory stays bounded by the video's length, at most one span per
/// `MINIMUM_DURATION`, however many frames or sound windows are marked.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash)]
pub struct VideoActivity {
    /// Ordered and apart by at least `StillStretches::MINIMUM_DURATION`.
    spans: Vec<Range<u64>>,
}

impl VideoActivity {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn from_spans(spans: impl IntoIterator<Item = Range<u64>>) -> Self {
        let mut activity = Self::new();
        for span in spans {
            activity.mark(span);
        }
        activity
    }

    pub fn spans(&self) -> &[Range<u64>] {
        &self.spans
    }

    /// Something happened at this instant: a new picture, for one.
    pub fn mark_at(&mut self, instant: u64) {
        self.mark(instant..instant);
    }

    /// Something happened during `range`. Marks usually arrive in order; one that arrives late is
    /// placed where it belongs.
    pub fn mark(&mut self, range: Range<u64>) {
        if let Some(last) = self.spans.last_mut()
            && range.start >= last.start
        {
            if Self::joins(last, &range) {
                last.end = last.end.max(range.end);
            } else {
                self.spans.push(range);
            }
            return;
        }
        let mut index = self.spans.partition_point(|s| s.start <= range.start);
        let mut merged = range;
        if index > 0 && Self::joins(&self.spans[index - 1], &merged) {
            index -= 1;
            merged = self.spans[index].start..self.spans[index].end.max(merged.end);
            self.spans.remove(index);
        }
        while index < self.spans.len() && Self::joins(&merged, &self.spans[index]) {
            merged = merged.start..merged.end.max(self.spans[index].end);
            self.spans.remove(index);
        }
        self.spans.insert(index, merged);
    }

    /// `later` starts at or after `earlier`.
    fn joins(earlier: &Range<u64>, later: &Range<u64>) -> bool {
        later.start <= earlier.end || later.start - earlier.end < StillStretches::MINIMUM_DURATION
    }
}
