//! A single-display video as one movie: its segments laid end to end at their start times on one
//! track. With a time map every track plays edited.

use objc2::rc::Retained;
use objc2_av_foundation::{
    AVAsset, AVAssetTrack, AVMediaTypeVideo, AVMutableComposition, AVMutableCompositionTrack, AVURLAsset,
};
use objc2_core_media::CMTime;
use trail_daemon_services::CaptureVideoSource;
use trail_logging::LogValue;

use super::{asset, audio, composition, time};
use crate::LOG;

pub(crate) struct Movie {
    pub composition: Retained<AVMutableComposition>,
    pub duration: CMTime,
    pub track_id: i32,
    /// The visible size of the first segment's screen.
    pub visible_size: Option<(usize, usize)>,
}

struct Previous {
    /// A track does not keep its asset alive.
    _asset: Retained<AVURLAsset>,
    track: Retained<AVAssetTrack>,
    end: CMTime,
}

pub(crate) const NO_MEDIA: &str = "The video has no recorded frames.";

#[allow(deprecated)]
fn time_end(track: &AVAssetTrack) -> CMTime {
    // SAFETY: the track is alive.
    time::end(unsafe { track.timeRange() })
}

pub(crate) fn make(video: &CaptureVideoSource) -> Result<Movie, String> {
    let laid = composition::new();
    // SAFETY: a constant string the framework exports for the life of the process.
    let media_type = unsafe { AVMediaTypeVideo };
    let track: Retained<AVMutableCompositionTrack> = composition::add_track(&laid, media_type).ok_or(NO_MEDIA)?;
    // The join of two segments of a continuous recording is shorter than this.
    let longest_seam = time::time(1, 10);
    let sliver = time::time(1, 1_000);
    let mut previous: Option<Previous> = None;
    let mut segments: Vec<_> = video.segments.iter().collect();
    segments.sort_by_key(|segment| segment.start_milliseconds);
    for (index, segment) in segments.iter().enumerate() {
        let source_asset = asset::open(&video.folder.join(&segment.file));
        let view: &AVAsset = &source_asset;
        let Some(source) = asset::tracks(view, media_type).into_iter().next() else {
            if asset::is_readable(view) {
                continue;
            }
            return Err("A video segment cannot be read.".to_owned());
        };
        let source_end = time_end(&source);
        // A segment's file runs on the video's clock and opens on a black picture before its
        // first real one, which lands just after its start (the writer rounds times to 1/600 s):
        // it plays from there, and the first segment holds that picture from zero so the movie
        // never opens black.
        let first = time::milliseconds(i64::try_from(segment.start_milliseconds).unwrap_or(i64::MAX - 2) + 2);
        if !time::is_before(first, source_end) {
            continue;
        }
        if index == 0 {
            composition::insert(&track, first, sliver, &source, time::zero())?;
            composition::stretch(&track, time::zero(), sliver, first);
        }
        // A stretch nobody recorded (the device's connection was replaced mid-video) holds the
        // last picture before it: left empty it would play black.
        if let Some(previous) = &previous {
            let end = time_end(&track);
            if time::is_before(longest_seam, time::subtract(first, end)) {
                composition::insert(&track, time::subtract(previous.end, sliver), sliver, &previous.track, end)?;
                composition::stretch(&track, end, sliver, time::subtract(first, end));
            }
        }
        composition::insert(&track, first, time::subtract(source_end, first), &source, first)?;
        previous = Some(Previous { _asset: source_asset, track: source, end: source_end });
    }
    // SAFETY: the track is alive.
    if unsafe { track.segments() }.count() == 0 {
        return Err(NO_MEDIA.to_owned());
    }
    // The recorder ends each segment on its last picture at the stop, so the track already runs
    // the video's length; an empty stretch would play black.
    let source_duration = time_end(&track);
    // The device's sound plays on the same timeline, cut at the video's end. A sound that cannot
    // be read is left out; the video still plays.
    if let Some(sound) = &video.audio
        && let Err(error) = audio::insert(
            &video.folder.join(&sound.file),
            sound.start_milliseconds.saturating_mul(1_000_000),
            source_duration,
            &laid,
        )
    {
        LOG.debug(
            "Video composition without sound",
            &[("file", LogValue::private(sound.file.clone())), ("error", LogValue::private(error))],
        );
    }
    let time_map = video.time_map.as_ref().filter(|map| !map.edits.is_empty());
    let duration = match time_map {
        Some(map) => {
            composition::apply(map, &laid);
            time_end(&track)
        }
        None => source_duration,
    };
    let visible_size = segments
        .first()
        .map(|segment| (usize::try_from(segment.width).unwrap_or(0), usize::try_from(segment.height).unwrap_or(0)));
    // SAFETY: the track is alive.
    let track_id = unsafe { track.trackID() };
    Ok(Movie { composition: laid, duration, track_id, visible_size })
}
