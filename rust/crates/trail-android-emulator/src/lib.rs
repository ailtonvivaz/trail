//! The Android Emulator provider: life cycle, session, input and stream.

#![forbid(unsafe_code)]

mod android_avd_skin_inspector;
mod android_device_frame_resolver;
mod android_emulator_camera_scene;
mod android_emulator_configuration;
mod android_emulator_device_provider;
mod android_emulator_host_sound;
mod android_emulator_input_driver;
mod android_emulator_launcher;
mod android_emulator_session_connection;
mod android_emulator_session_emulator_connection;
mod android_emulator_talkback_keyboard;
mod android_fold_art;
mod command_pipe;
mod device_art;
mod files;
mod fold;
#[cfg(test)]
mod test_support;
mod text;

pub use android_avd_skin_inspector::*;
pub use android_device_frame_resolver::*;
pub use android_emulator_camera_scene::*;
pub use android_emulator_configuration::*;
pub use android_emulator_device_provider::*;
pub use android_emulator_host_sound::*;
pub use android_emulator_input_driver::*;
pub use android_emulator_launcher::*;
pub use android_emulator_session_connection::*;
pub use android_emulator_session_emulator_connection::*;
pub use android_emulator_talkback_keyboard::*;
pub use android_fold_art::*;
pub use command_pipe::*;
pub use device_art::*;
pub use fold::*;
