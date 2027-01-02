//! The applications of an iOS Simulator (inventory, icons, install, lifecycle, details, export
//! and links), and the host folders that say when the installed apps or the regional settings of a
//! simulator changed.
//!
//! A simulator only exists on a Mac, so the crate is empty elsewhere.
#![cfg(target_os = "macos")]

mod application_artifact;
mod application_details;
mod application_icon;
mod application_inventory_watcher;
mod application_provider;
mod folder_watch;
mod native;
mod property_list;
mod regional_watcher;

pub use application_icon::bundle_presentation;
pub use application_inventory_watcher::IosSimulatorApplicationInventoryWatcher;
pub use application_provider::IosSimulatorApplicationProvider;
pub use folder_watch::ios_simulator_folder_changes;
pub use regional_watcher::IosSimulatorRegionalWatcher;

#[cfg(test)]
mod tests;
