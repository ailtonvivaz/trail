//! VoiceOver of an iOS Simulator, as a tool.

mod connection;
mod tool_provider;

pub use connection::*;
pub use tool_provider::screen_reader_availability;
#[cfg(test)]
pub(crate) use tool_provider::{
    VoiceOverCommandPath, speech_rate, utterances, voice_over_command_names, voice_over_path,
};
