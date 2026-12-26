//! The Apple frameworks behind the sound file and the video reads. Another system's encoder stands
//! beside this module with the same types.
#![allow(unsafe_code)]

mod audio_file;
mod eld_decoder;
mod host_time;
mod media_reader;
mod pcm_converter;
mod picture;
mod support;

pub(crate) use audio_file::{AudioFile, AudioFileCloser, AudioFormat, AudioSample, CloseOutcome};
pub(crate) use eld_decoder::EldDecoder;
pub(crate) use host_time::{mach_nanoseconds, uptime_nanoseconds};
#[cfg(test)]
pub(crate) use media_reader::duration_seconds;
pub(crate) use media_reader::{SoundChunk, read_pictures, read_sound};
pub(crate) use pcm_converter::PcmConverter;
pub(crate) use picture::Picture;
pub use picture::same_pictures;
pub(crate) use support::SoundError;
