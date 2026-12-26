//! Input and accessibility perception of an iOS Simulator: the `dtuhidd` and Indigo HID
//! transports, the plan they share, keyboard focus, directed typing and the Perception mapper.
//!
//! A simulator only exists on a Mac, so the crate is empty elsewhere.
#![cfg(target_os = "macos")]

mod accessibility_focus;
mod accessibility_surface;
mod booted_device;
mod directed_typing;
mod dtuhid_channel;
mod dtuhid_connection;
mod dtuhid_session;
mod dtuhid_transport;
mod dtuhid_wire;
mod guest_notifier;
mod indigo_message;
mod indigo_session;
mod indigo_transport;
mod input_plan;
mod input_transport;
mod native;
mod navigation_style;
mod perception_mapper;
mod perception_tree;
mod process_identity;
#[cfg(test)]
mod tests;
mod touch_tracker;
mod touchscreens;

pub use accessibility_focus::*;
pub use accessibility_surface::*;
pub use directed_typing::*;
pub use dtuhid_connection::IosSimulatorDtuhidTiming;
pub use dtuhid_transport::IosSimulatorDtuhidTransport;
pub use guest_notifier::*;
pub use indigo_transport::IosSimulatorIndigoTransport;
pub use input_plan::*;
pub use input_transport::*;
pub use navigation_style::*;
pub use perception_mapper::*;
pub use perception_tree::*;
pub use process_identity::*;
