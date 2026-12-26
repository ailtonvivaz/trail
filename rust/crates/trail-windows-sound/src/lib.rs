//! Sound on Windows: plays an Emulator's sound on the output the person chose, records the computer's
//! microphone and lists the outputs and inputs, through WASAPI.
#![cfg(windows)]

mod endpoints;
mod event;
mod host_microphone;
mod host_sound_outputs;
mod host_sound_player;
mod stream;
mod system_devices;

pub use host_microphone::host_microphone;
pub use host_sound_outputs::host_sound_outputs;
pub use host_sound_player::sound_player;

/// Whether the computer can have outputs and inputs. Every Windows can: one without any now gets them
/// when the person connects one.
pub fn is_available() -> bool {
    true
}
