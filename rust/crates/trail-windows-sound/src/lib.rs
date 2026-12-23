//! Sound on Windows: plays an Emulator's sound on the output the person chose and lists the outputs,
//! through WASAPI.
#![cfg(windows)]

mod endpoints;
mod host_sound_outputs;
mod host_sound_player;

pub use host_sound_outputs::host_sound_outputs;
pub use host_sound_player::sound_player;

/// Whether the computer can have outputs. Every Windows can: one without any now gets them when the
/// person connects one.
pub fn is_available() -> bool {
    true
}
