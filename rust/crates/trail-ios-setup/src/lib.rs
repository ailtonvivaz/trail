//! The iOS Simulator side of platform setup: what is missing between "Xcode installed" and "an
//! iPhone in the list", and the steps that put it there.
//!
//! - `provider`: the platform setup provider.
//! - `detection`: what is still missing, as a platform setup entry and plan.
//! - `setup_run`: downloads the runtime with `xcodebuild` and creates the device with `simctl`.
//! - `catalog`, `probe_models`: the models and systems a new device can be made from.
//! - `download_index`: Apple's index of downloadable runtimes, cached on disk.
//! - `download_output_parser`: what `xcodebuild -downloadPlatform` prints.
//! - `runtime_watcher`: a runtime installed or removed outside Trail.
//! - `tool_running`, `process_launching`, `disk_space`: what reaches the Mac.
#![cfg(target_os = "macos")]

mod catalog;
mod detection;
mod disk_space;
mod download_index;
mod download_output_parser;
mod native;
mod probe_models;
mod process_launching;
mod provider;
mod runtime_watcher;
mod setup_run;
#[cfg(test)]
mod tests;
mod tool_running;

pub use disk_space::{HostDiskSpaceReading, SystemHostDiskSpaceReader};
pub use download_index::{
    HttpSimulatorIndexFetcher, SIMULATOR_INDEX_URL, SimulatorDownloadIndex, SimulatorDownloadable,
    SimulatorIndexFetchError, SimulatorIndexFetching, WallClock,
};
pub use download_output_parser::{XcodeDownloadLineEvent, XcodeDownloadOutputParser, classify_download_failure};
pub use process_launching::{
    LaunchedSetupProcess, PosixSetupProcessLauncher, SetupProcessChunk, SetupProcessExit, SetupProcessHandle,
    SetupProcessLaunchError, SetupProcessLaunching, SetupProcessSpec, SetupProcessStream,
};
pub use provider::{ChangesSource, IosPlatformSetupProvider, IosSetupParts, ToolchainResolution, ToolchainSource};
pub use runtime_watcher::IosSimulatorRuntimeWatcher;
pub use setup_run::SetupCancellationTimings;
pub use tool_running::{SimulatorXcodeToolRunner, XcodeToolInvocation, XcodeToolOutput, XcodeToolRunning};
