//! The CoreDevice services a booted iOS Simulator publishes to its host: the displays and their
//! updates, motion and the hinge angle, the hinge and orientation controls, and the host authority
//! of a foldable built on them.
#![cfg(target_os = "macos")]

mod channel;
mod client;
mod connection;
mod display_report;
mod fold_hardware;
mod fold_screen_geometry;
mod host_fold;
mod lit_panel_settle;
mod motion;
pub mod native;
mod protocol;
mod purple_orientation;
mod screen_map;
mod single_display_turn;
mod subscription;
mod virtual_machine_control;
mod xpc_dictionary;

#[cfg(test)]
mod tests;

pub use channel::*;
pub use client::*;
pub use connection::*;
pub use display_report::*;
pub use fold_hardware::*;
pub use fold_screen_geometry::*;
pub use host_fold::*;
pub use lit_panel_settle::*;
pub use motion::*;
pub use protocol::*;
pub use purple_orientation::*;
pub use screen_map::*;
pub use single_display_turn::*;
pub use virtual_machine_control::*;
pub use xpc_dictionary::*;
