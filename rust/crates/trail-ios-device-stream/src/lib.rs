//! The screen of a physical iPhone or iPad as Trail streams it: the one device stream of a Session
//! connection behind bounded mailboxes, the USB capture CoreMediaIO offers for iOS 26 or earlier,
//! the decoder configuration of its HEVC pictures, and the device's sound during a recording.
#![cfg(target_os = "macos")]

mod audio_source;
mod cmio_screen_stream;
mod hevc_configuration;
mod mailbox;
mod mirror_admission;
mod native;
mod screen_stream_hub;

#[cfg(test)]
mod tests;

pub use audio_source::*;
pub use cmio_screen_stream::*;
pub use hevc_configuration::*;
pub use mailbox::*;
pub use mirror_admission::*;
pub use screen_stream_hub::*;
