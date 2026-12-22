//! The simulated microphone of an iOS Simulator: Trail Microphone (the virtual audio device a
//! simulator reads), what Trail plays into it, when the app under test records it, and the Mac's
//! side of it: its inputs, their capture, and the audio a file or speech renders to.
//!
//! A simulator only exists on a Mac, so the crate is empty elsewhere.
#![cfg(target_os = "macos")]

mod host_microphone_capture;
mod ios_simulator_microphone_provider;
mod live_audio_ring;
mod microphone_audio;
mod microphone_driver_adapter;
mod native;
mod simulator_microphone_activity;
mod trail_microphone_driver;
mod trail_microphone_playback;

pub use host_microphone_capture::*;
pub use ios_simulator_microphone_provider::*;
pub use live_audio_ring::*;
pub use microphone_audio::*;
pub use microphone_driver_adapter::*;
pub use native::{MicrophonePcmRenderer, PcmBuffer, PcmFile};
pub use simulator_microphone_activity::*;
pub use trail_microphone_driver::*;
pub use trail_microphone_playback::*;

use trail_logging::{Area, Logger};

static LOG: Logger = Logger::new(Area::Ios, "microphone");
