//! The accessibility tree and settings of an iOS Simulator, read on the host.
//!
//! A simulator only exists on a Mac, so the crate is empty elsewhere.
#![cfg(target_os = "macos")]

mod bridge;
mod elements;
mod errors;
mod field_writing;
mod hit_geometry;
mod hit_test_batch;
mod host_settings;
mod inspecting;
mod native;
mod settings;
mod stale_root;
mod surface_adapter;
mod text;
mod tool_provider;
mod traversal;
mod tree_view;
mod turn;

pub use bridge::IosSimulatorAccessibilityBridge;
pub use inspecting::*;
pub use settings::*;
pub use stale_root::IosAccessibilityAppAccessRestoring;
pub use surface_adapter::IosAccessibilitySurfaceAdapter;
pub use tool_provider::IosSimulatorAccessibilityTools;
pub use tree_view::*;
