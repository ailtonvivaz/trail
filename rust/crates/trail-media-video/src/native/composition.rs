//! A composition: its tracks, what is laid on them and the edits of a time map.

use objc2::rc::Retained;
use objc2_av_foundation::{AVAssetTrack, AVMediaType, AVMutableComposition, AVMutableCompositionTrack};
use objc2_core_media::CMTime;
use trail_runtime::VideoTimeMap;

use super::foundation::error_text;
use super::time;

pub(crate) fn new() -> Retained<AVMutableComposition> {
    // SAFETY: a new, empty composition.
    unsafe { AVMutableComposition::composition() }
}

pub(crate) fn add_track(
    composition: &AVMutableComposition,
    media_type: Option<&AVMediaType>,
) -> Option<Retained<AVMutableCompositionTrack>> {
    // SAFETY: the composition is alive; zero asks it to choose the track's id.
    unsafe { composition.addMutableTrackWithMediaType_preferredTrackID(media_type?, 0) }
}

pub(crate) fn insert(
    track: &AVMutableCompositionTrack,
    start: CMTime,
    duration: CMTime,
    source: &AVAssetTrack,
    at: CMTime,
) -> Result<(), String> {
    // SAFETY: both tracks are alive.
    unsafe { track.insertTimeRange_ofTrack_atTime_error(time::range(start, duration), source, at) }
        .map_err(|error| error_text(Some(error)))
}

pub(crate) fn stretch(track: &AVMutableCompositionTrack, start: CMTime, duration: CMTime, to: CMTime) {
    // SAFETY: the track is alive.
    unsafe { track.scaleTimeRange_toDuration(time::range(start, duration), to) };
}

/// Removes or speeds up each edited stretch on every track of `composition`, which runs on the
/// source clock. The last edit goes first, so the earlier ones keep their source times.
pub(crate) fn apply(map: &VideoTimeMap, composition: &AVMutableComposition) {
    for edit in map.edits.iter().rev() {
        let range = time::range(
            time::nanoseconds(edit.source.start),
            time::subtract(time::nanoseconds(edit.source.end), time::nanoseconds(edit.source.start)),
        );
        // SAFETY: the composition is alive.
        unsafe {
            if edit.output.is_empty() {
                composition.removeTimeRange(range);
            } else {
                composition.scaleTimeRange_toDuration(range, time::nanoseconds(edit.output.end - edit.output.start));
            }
        }
    }
}
