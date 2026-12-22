//! What Android emulators and physical devices share: the adb server, the SDK tools, host
//! commands, emulator discovery, and the providers built over `adb shell`.
//!
//! - [`adb`]: a client of the adb server's smart-socket protocol, without spawning `adb`.
//! - [`tooling`]: where the Android SDK and its executables are.
//! - [`command`]: how `adb` and `emulator` run, behind a trait tests replace.
//! - [`emulator`]: which AVDs exist, which run, and in what state.

#![forbid(unsafe_code)]

pub mod adb;
pub mod adb_device_tracker;
mod apk_package_identifier;
mod application_context_provider;
mod application_provider;
mod binary_manifest;
pub mod command;
mod command_failure;
pub mod dev_server_reverse;
mod device_change_waiter;
pub mod device_restore;
mod device_user;
pub mod display_geometry_reader;
pub mod emulator;
mod launcher_settle_probe;
pub mod log;
mod log_follower;
mod microphone;
pub mod process_exit_waiter;
pub mod protected_screen_reader;
mod running_instance;
pub mod screen_reader_touch_routing;
mod screenshot_capture;
mod screenshot_command;
mod shell_command;
pub mod single_display;
mod synchronization_observation_gate;
mod talkback;
mod talkback_restore;
pub mod tooling;
pub mod uhid_keyboard;

pub use adb_device_tracker::{AdbSocket, AdbSocketConnecting, AndroidAdbDeviceTracker, Backoff, TrackerLog};
pub use apk_package_identifier::{AndroidAPKPackageIdentifier, AndroidAPKReadError};
pub use application_context_provider::*;
pub use application_provider::*;
pub use binary_manifest::{AndroidBinaryManifest, AndroidBinaryManifestFacts};
pub use command_failure::{EXECUTOR_CODE, command_failure, display_read_error, is_command_failure};
pub use dev_server_reverse::{AndroidDevServerReverseLedger, ApplicationDevServer, ApplicationDevServerSetting};
pub use device_change_waiter::{AndroidDeviceChangeWaiter, AndroidDeviceListChanges};
pub use device_restore::{AndroidAccessibilityRestore, AndroidClipboardRestore, AndroidSettingRestoreOperation};
pub use device_user::{AndroidDeviceUser, AndroidDeviceUserResolver};
pub use display_geometry_reader::{AndroidDisplayGeometryReader, DisplayReadError};
pub use launcher_settle_probe::{AndroidLauncherSettleProbe, Observation as LauncherObservation};
pub use log_follower::*;
pub use microphone::*;
pub use running_instance::{AndroidRunningInstance, AndroidToolsTargetConnection};
pub use screenshot_capture::*;
pub use screenshot_command::*;
pub use shell_command::{AndroidShell, AndroidShellCommand, AndroidShellWord};
pub use synchronization_observation_gate::{
    AndroidSynchronizationObservationGate, AndroidSynchronizationVisualSubscription,
};
pub use talkback::*;
pub use talkback_restore::*;
