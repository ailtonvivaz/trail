//! The simulated microphone: one source per device, the providers that play it and the Mac's own
//! microphone as they use it.

mod host_microphone;
mod microphone_controller;
mod microphone_level_meter;
mod microphone_models;
mod microphone_providers;
mod microphone_renderer;

pub use host_microphone::*;
pub use microphone_controller::*;
pub use microphone_level_meter::*;
pub use microphone_models::*;
pub use microphone_providers::*;
pub use microphone_renderer::*;
