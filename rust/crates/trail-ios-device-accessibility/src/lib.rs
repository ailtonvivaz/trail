//! The accessibility tree and VoiceOver of a physical iPhone or iPad: the remote accessibility
//! protocol (DTX, binary property lists, keyed archives, AXP messages and the client), the session
//! around it, the reader and its mapping to Trail's perception, the coordinate spaces, VoiceOver's
//! state and speech, the restart of the phone's accessibility daemon and the process lookup.

#![cfg(any(target_os = "macos", target_os = "linux", windows))]

mod axp_messages;
mod binary_plist;
mod binary_plist_writer;
mod dtx_message;
mod ios_device_accessibility_perception_mapper;
mod ios_device_accessibility_reader;
mod ios_device_accessibility_seams;
mod ios_device_accessibility_service_restart;
mod ios_device_application_process_lookup;
mod ios_device_ax_coordinates;
mod ios_device_ax_error;
mod ios_device_remote_ax_session;
mod ios_device_voice_over_observation;
mod ios_device_voice_over_speech;
mod keyed_archive;
mod keyed_archive_builder;
mod remote_ax_client;
#[cfg(any(test, feature = "testing"))]
pub mod testing;
#[cfg(test)]
mod tests;

pub use axp_messages::*;
pub use binary_plist::*;
pub use dtx_message::*;
pub use ios_device_accessibility_perception_mapper::*;
pub use ios_device_accessibility_reader::*;
pub use ios_device_accessibility_seams::*;
pub use ios_device_accessibility_service_restart::*;
pub use ios_device_application_process_lookup::*;
pub use ios_device_ax_coordinates::*;
pub use ios_device_ax_error::*;
pub use ios_device_remote_ax_session::*;
pub use ios_device_voice_over_observation::*;
pub use ios_device_voice_over_speech::*;
pub use keyed_archive::*;
pub use keyed_archive_builder::*;
pub use remote_ax_client::*;
