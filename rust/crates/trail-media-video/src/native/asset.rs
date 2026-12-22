//! Media files and their tracks.

use std::path::Path;

use objc2::rc::Retained;
use objc2_av_foundation::{AVAsset, AVAssetTrack, AVMediaType, AVURLAsset};

use super::foundation::file_url;

pub(crate) fn open(path: &Path) -> Retained<AVURLAsset> {
    // SAFETY: a file URL and no options.
    unsafe { AVURLAsset::URLAssetWithURL_options(&file_url(path), None) }
}

/// The asset's tracks of one media type. It reads the file, so it blocks.
#[allow(deprecated)]
pub(crate) fn tracks(asset: &AVAsset, media_type: Option<&AVMediaType>) -> Vec<Retained<AVAssetTrack>> {
    let Some(media_type) = media_type else { return Vec::new() };
    // SAFETY: the asset is alive and the type is the framework's own.
    unsafe { asset.tracksWithMediaType(media_type) }.to_vec()
}

/// Whether the file opened: one that did not lists no tracks, like one that has none.
#[allow(deprecated)]
pub(crate) fn is_readable(asset: &AVAsset) -> bool {
    // SAFETY: the asset is alive.
    unsafe { asset.isReadable() }
}

/// The stored size of the first video track.
pub(crate) fn video_size(path: &Path) -> Option<(i64, i64)> {
    let asset = open(path);
    // SAFETY: a constant string the framework exports for the life of the process.
    let track = tracks(&asset, unsafe { objc2_av_foundation::AVMediaTypeVideo }).into_iter().next()?;
    // SAFETY: the track is alive.
    #[allow(deprecated)]
    let size = unsafe { track.naturalSize() };
    Some((size.width as i64, size.height as i64))
}
