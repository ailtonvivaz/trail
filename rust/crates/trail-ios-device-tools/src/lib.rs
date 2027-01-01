//! The tools of a physical iPhone or iPad: location, clipboard, language and region, accessibility
//! settings and tree, VoiceOver, and React Native discovery, joined with the logs, crashes and
//! performance of `trail-ios-device-diagnostics` into one tool provider.
//!
//! A physical device is only served from a Mac, so the crate is empty elsewhere.
#![cfg(any(target_os = "macos", target_os = "linux", windows))]

mod accessibility;
mod change_guard;
mod clipboard;
mod location;
mod network;
mod react_native;
mod regional;
mod screen_reader;
mod state_capabilities;
mod tool_provider;

#[cfg(test)]
mod tests;

pub use accessibility::*;
pub use change_guard::*;
pub use state_capabilities::*;
pub use tool_provider::*;
