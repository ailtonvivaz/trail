//! The only code here that talks to Apple's frameworks and to the system, behind a safe interface.
#![allow(unsafe_code)]

mod audio_route;
mod core_audio;
mod hevc;
mod message;
mod processes;
mod rotation;
mod simulator_kit;
mod surface;
mod tcc;

pub use audio_route::CoreSimulatorAudioPort;
pub use core_audio::*;
pub use hevc::{HevcEncoder, HevcSample, YuvBuffer};
pub use processes::*;
pub use rotation::PixelRotation;
pub use simulator_kit::LiveSimulatorKitRuntime;
pub use surface::{BGRA, Surface};
pub use tcc::audio_capture_preflight;
