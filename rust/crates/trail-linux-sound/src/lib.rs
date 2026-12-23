//! Sound on Linux: plays an Emulator's sound on the output the person chose and lists the outputs.
//! It speaks the PulseAudio protocol, which PipeWire answers too, over the user's own socket.
#![cfg(target_os = "linux")]
#![forbid(unsafe_code)]

mod connection;
mod host_sound_outputs;
mod host_sound_player;

pub use connection::is_available;
pub use host_sound_outputs::LinuxHostSoundOutputs;
pub use host_sound_player::LinuxSoundPlayer;
