//! The daemon's admission and life cycle: who uses each device, transitions and an orderly stop.
//!
//! Transport-neutral: HTTP and WebSocket handlers call [`DaemonApplication`] and map what it
//! answers at the outer boundary.

#![forbid(unsafe_code)]

mod daemon_application;
mod daemon_feature;
mod device_driver_directory;
mod device_driver_presence;
mod device_occupants;
mod features;
pub use features::camera::{CameraBackend, CameraLeaseOwnership, DaemonCameraController, DaemonCameraState};
pub use features::captures::ScreenReaderSpeechBatches;
pub use features::microphone_driver::{
    DaemonMicrophoneDriverAction, DaemonMicrophoneDriverControlling, DaemonMicrophoneDriverReport,
    DaemonMicrophoneDriverSimulator, DaemonMicrophoneDriverStatus,
};
pub use features::microphone_presets::{DaemonMicrophonePreset, DaemonMicrophonePresetLibrary};
pub use features::network_traffic::{
    DaemonNetworkTrafficController, NetworkProxyFactory, NetworkProxyServing, NetworkTrafficConfiguration,
    ReactNativeLocating, materially_differs,
};
pub use features::platform_setup::{
    PlatformSetupClock, PlatformSetupDiskSpace, PlatformSetupJobStore, PlatformSetupNetworkMonitoring,
    PlatformSetupService, PlatformSetupServiceConfiguration, PlatformSetupStart, PlatformSetupTarget,
    PlatformSetupTimings, SystemPlatformSetupClock,
};
pub use features::scenario_runs::{ScenarioRunSelector, ScenarioRunStart};
pub use features::simulator_profile::DaemonSimulatorProfileController;
pub use features::sound_output::{DaemonSoundOutputs, SoundOutputProviders};
mod platform_signals;
mod read_past_mutations;

pub use daemon_application::*;
pub use daemon_feature::*;
pub use device_driver_directory::*;
pub use device_driver_presence::*;
pub use device_occupants::*;
pub use read_past_mutations::read_past_mutations;
