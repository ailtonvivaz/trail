//! The simulated microphone of an iOS Simulator: Trail Microphone (the virtual audio device a
//! simulator reads), what Trail plays into it, when the app under test records it, and the Mac's
//! side of it: its inputs, their capture, and the audio a file or speech renders to. And the other
//! way: where a simulator's sound plays on the Mac, and the Mac's outputs.
//!
//! A simulator only exists on a Mac, so the crate is empty elsewhere.
#![cfg(target_os = "macos")]

mod host_microphone_capture;
mod host_sound_outputs;
mod host_sound_player;
mod ios_simulator_microphone_provider;
mod ios_simulator_sound_output_provider;
mod live_audio_ring;
mod microphone_audio;
mod microphone_driver_adapter;
mod native;
mod silent_output_level;
mod simulator_microphone_activity;
mod trail_microphone_driver;
mod trail_microphone_playback;

pub use host_microphone_capture::*;
pub use host_sound_outputs::*;
pub use host_sound_player::*;
pub use ios_simulator_microphone_provider::*;
pub use ios_simulator_sound_output_provider::*;
pub use live_audio_ring::*;
pub use microphone_audio::*;
pub use microphone_driver_adapter::*;
pub use native::{MicrophonePcmRenderer, PcmBuffer, PcmFile};
pub(crate) use silent_output_level::*;
pub use simulator_microphone_activity::*;
pub use trail_microphone_driver::*;
pub use trail_microphone_playback::*;

use trail_logging::{Area, Logger};

static LOG: Logger = Logger::new(Area::Ios, "microphone");
