//! The slim profile of an iOS Simulator: which of the guest's features stay unloaded, the override
//! store and the journal of what has to be undone, and what a Simulator costs the Mac.
//!
//! A simulator only exists on a Mac, so the crate is empty elsewhere.
#![cfg(target_os = "macos")]

mod app_binary;
mod app_entitlements;
mod app_feature_inference;
mod apple_widget_meter;
mod feature_catalog;
mod feature_gate;
mod files;
mod home_layout_store;
mod launchd_control;
mod mach_o_reader;
mod native;
mod override_store;
mod poster_gallery_reaper;
mod process_sampler;
mod profile_reconciler;
mod runtime_inventory;
mod slim_environment;
mod slim_journal;
mod slim_service;

#[cfg(test)]
mod tests;

pub use app_entitlements::SimulatorAppEntitlements;
pub use app_feature_inference::SimulatorAppFeatureInference;
pub use apple_widget_meter::AppleWidgetMeter;
pub use feature_catalog::*;
pub use feature_gate::SimulatorFeatureGate;
pub use home_layout_store::SimulatorHomeLayoutStore;
pub use launchd_control::*;
pub use mach_o_reader::MachOReader;
pub use override_store::*;
pub use poster_gallery_reaper::{PosterGalleryReaper, core_simulator_data_directory};
pub use process_sampler::*;
pub use profile_reconciler::SimulatorProfileReconciler;
pub use runtime_inventory::*;
pub use slim_environment::SimulatorSlimEnvironment;
pub use slim_journal::*;
pub use slim_service::*;
