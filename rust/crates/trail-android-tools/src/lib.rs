//! Tools on an Android device or emulator.

#![forbid(unsafe_code)]

mod accessibility;
mod app_data;
mod backing;
mod biometrics;
mod camera;
mod clipboard;
mod crashes;
mod device;
mod emulator;
mod location;
mod logs;
mod microphone;
mod network;
mod performance;
mod permissions;
mod react_native;
mod regional;
mod screen_reader;
mod sound_output;
mod text;

pub use accessibility::*;
pub use app_data::*;
pub use backing::*;
pub use biometrics::*;
pub use camera::*;
pub use crashes::*;
pub use device::*;
pub use emulator::*;
pub use logs::*;
pub use microphone::*;
pub use network::*;
pub use performance::*;
pub use permissions::*;
pub use regional::*;
pub use screen_reader::*;
pub use sound_output::*;

#[cfg(test)]
mod tests;
