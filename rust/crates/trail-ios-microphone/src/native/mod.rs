//! The only code here that talks to Apple's frameworks and to the system, behind a safe interface.
#![allow(unsafe_code)]

mod capture;
mod core_audio;
mod files;
mod pcm;
mod playback;
mod signals;
mod signature;
mod sound_queue;
mod speech;

pub(crate) use capture::*;
pub(crate) use core_audio::*;
pub(crate) use files::*;
pub(crate) use pcm::{DecodeError, decode_file};
pub use pcm::{MicrophonePcmRenderer, PcmBuffer, PcmFile};
pub(crate) use playback::*;
pub(crate) use signals::*;
pub(crate) use signature::*;
pub(crate) use sound_queue::*;
pub(crate) use speech::*;
