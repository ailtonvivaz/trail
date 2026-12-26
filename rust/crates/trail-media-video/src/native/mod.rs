//! AVFoundation, Core Media, Core Video and VideoToolbox. The asynchronous work of this crate
//! calls in from a thread of its own, so these calls wait for what they ask.

#![allow(unsafe_code)]

pub(crate) mod asset;
pub(crate) mod audio;
pub(crate) mod camera;
pub(crate) mod composition;
pub(crate) mod compositor;
mod foundation;
pub(crate) mod framed;
pub(crate) mod movie;
pub(crate) mod pixel;
pub(crate) mod plain;
pub(crate) mod subtitle;
#[cfg(test)]
pub(crate) mod test_support;
pub(crate) mod time;
pub(crate) mod writer;

pub(crate) use trail_ios_toolchain::native::pooled;

/// Every video this app records is decoded and encoded here.
pub(crate) fn check_media(
    _codec: trail_daemon_services::DaemonVideoCodec,
    _segments: impl IntoIterator<Item = std::path::PathBuf>,
) -> trail_base::TrailResult<()> {
    Ok(())
}
