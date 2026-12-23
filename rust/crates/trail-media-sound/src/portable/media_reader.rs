//! The sound and the pictures of a file, read again.

use std::path::Path;

use syom::DecodeOptions;
use trail_base::{TrailError, TrailErrorCode, TrailResult};

use super::SoundError;

/// How much sound is handed over at a time.
const CHUNK_FRAMES: usize = 4_096;

pub(crate) struct SoundChunk {
    /// Interleaved.
    pub samples: Option<Vec<f32>>,
    pub frames: usize,
    pub channels: usize,
    pub sample_rate: u32,
    /// Where the chunk plays in the file.
    pub at_nanoseconds: u64,
}

pub(crate) fn read_sound(file: &Path, mut each: impl FnMut(SoundChunk) -> TrailResult<()>) -> TrailResult<()> {
    let sound = syom::read_with(file, &DecodeOptions::unbounded()).map_err(|error| {
        TrailError::new(TrailErrorCode::Internal, "The video's sound cannot be read.")
            .detail("cause", error.to_string())
    })?;
    let (channels, sample_rate) = (sound.channels.len(), sound.sample_rate);
    let length = sound.channels.first().map_or(0, Vec::len);
    for start in (0..length).step_by(CHUNK_FRAMES) {
        let end = (start + CHUNK_FRAMES).min(length);
        let samples = (start..end).flat_map(|frame| sound.channels.iter().map(move |plane| plane[frame])).collect();
        each(SoundChunk {
            samples: Some(samples),
            frames: end - start,
            channels,
            sample_rate,
            at_nanoseconds: start as u64 * 1_000_000_000 / u64::from(sample_rate.max(1)),
        })?;
    }
    Ok(())
}

#[cfg(test)]
pub(crate) fn duration_seconds(file: &Path) -> f64 {
    let mut end = 0.0;
    read_sound(file, |chunk| {
        end = chunk.at_nanoseconds as f64 / 1e9 + chunk.frames as f64 / f64::from(chunk.sample_rate);
        Ok(())
    })
    .expect("the file is read");
    end
}

/// A picture of a video. No video is decoded here, so there is none.
pub(crate) enum Picture {}

impl Picture {
    pub fn same(&self, _other: &Picture) -> bool {
        match *self {}
    }
}

pub(crate) fn read_pictures(
    _file: &Path,
    _each: impl FnMut(u64, Option<Picture>) -> TrailResult<()>,
) -> TrailResult<()> {
    Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "Reading a video's pictures again needs macOS."))
}

/// A decoder of the iPhone's sound. There is none here.
pub(crate) enum EldDecoder {}

impl EldDecoder {
    pub fn new(
        _audio_specific_config: &[u8],
        _sample_rate: u32,
        _channels: u32,
        _frames_per_packet: u32,
    ) -> Result<Self, SoundError> {
        Err(SoundError::new("AAC-ELD is not decoded on this system"))
    }

    pub fn decodes(&self, _audio_specific_config: &[u8], _sample_rate: u32, _channels: u32) -> bool {
        match *self {}
    }

    pub fn decode(&mut self, _payload: &[u8], _frames_per_packet: u32) -> Result<Option<Vec<f32>>, SoundError> {
        match *self {}
    }
}
