//! The screen of a physical iPhone or iPad as Trail streams it: the one device stream of a Session
//! connection behind bounded mailboxes, the USB capture CoreMediaIO offers for iOS 26 or earlier,
//! the decoder configuration of its HEVC pictures, and the device's sound during a recording.
#![cfg(any(target_os = "macos", target_os = "linux", windows))]

mod audio_source;
#[cfg(target_os = "macos")]
mod cmio_screen_stream;
mod hevc_configuration;
mod mailbox;
mod mirror_admission;
#[cfg(target_os = "macos")]
mod native;
#[cfg(not(target_os = "macos"))]
mod portable;
mod screen_stream_hub;

#[cfg(test)]
mod tests;

pub use audio_source::*;
#[cfg(target_os = "macos")]
pub use cmio_screen_stream::*;
pub use hevc_configuration::*;
pub use mailbox::*;
pub use mirror_admission::*;
#[cfg(not(target_os = "macos"))]
pub use portable::IosDeviceCmioScreenStream;
pub use screen_stream_hub::*;
