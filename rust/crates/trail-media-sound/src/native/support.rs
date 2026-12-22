//! What the framework wrappers share.

use std::fmt;
use std::path::Path;

use objc2::rc::Retained;
use objc2_core_audio_types::AudioStreamBasicDescription;
use objc2_foundation::{NSError, NSString, NSURL};

/// Why the sound could not be encoded, decoded or written.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SoundError(String);

impl SoundError {
    pub fn new(description: impl Into<String>) -> Self {
        Self(description.into())
    }

    pub fn of(error: &NSError) -> Self {
        Self(format!("{} ({} {})", error.localizedDescription(), error.domain(), error.code()))
    }
}

impl fmt::Display for SoundError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.0)
    }
}

impl std::error::Error for SoundError {}

pub(super) fn file_url(path: &Path) -> Retained<NSURL> {
    NSURL::fileURLWithPath(&NSString::from_str(&path.to_string_lossy()))
}

/// A format with no fixed bytes per packet (a compressed one).
pub(super) fn compressed_description(
    format_id: u32,
    sample_rate: u32,
    channels: u32,
    frames_per_packet: u32,
) -> AudioStreamBasicDescription {
    AudioStreamBasicDescription {
        mSampleRate: f64::from(sample_rate),
        mFormatID: format_id,
        mFormatFlags: 0,
        mBytesPerPacket: 0,
        mFramesPerPacket: frames_per_packet,
        mBytesPerFrame: 0,
        mChannelsPerFrame: channels,
        mBitsPerChannel: 0,
        mReserved: 0,
    }
}
