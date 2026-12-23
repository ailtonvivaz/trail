//! An iOS Simulator's screen as Trail reads it: the framebuffer SimulatorKit exposes, the H.264
//! stream and still images made from it, the video recorded from it, and the sound of the guest's
//! processes.
//!
//! A simulator only exists on a Mac, so the crate is empty elsewhere.
#![cfg(target_os = "macos")]

mod audio;
mod audio_route;
mod display_probe;
mod native;
mod screenshot_provider;
mod sound_route;
mod stream;
#[cfg(test)]
mod test_support;
mod video;

pub use audio::*;
pub use audio_route::*;
pub use display_probe::*;
pub use screenshot_provider::*;
pub use sound_route::*;
pub use stream::*;
pub use video::*;
