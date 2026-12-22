//! Tools on an Android device or emulator.

#![forbid(unsafe_code)]

mod app_data;
mod backing;
mod clipboard;
mod crashes;
mod emulator;
mod location;
mod logs;
mod microphone;
mod performance;
mod permissions;
mod react_native;
mod regional;
mod text;

pub use app_data::*;
pub use backing::*;
pub use crashes::*;
pub use emulator::*;
pub use logs::*;
pub use microphone::*;
pub use performance::*;
pub use permissions::*;
pub use regional::*;

#[cfg(test)]
mod tests;
