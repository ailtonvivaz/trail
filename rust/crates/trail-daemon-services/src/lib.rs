//! What the Trail daemon keeps on disk and the services around it, independent of the wire: the
//! settings and libraries of its data folder, the crash collection, the gallery of Captures and the
//! controllers that run over a Session.

#![forbid(unsafe_code)]

mod atomic_file;
mod daemon_application_icon_store;
mod daemon_application_models;
mod daemon_capture_exports;
mod daemon_capture_format;
mod daemon_capture_manifest;
mod daemon_capture_settings_store;
mod daemon_capture_store;
mod daemon_crash_store;
mod daemon_deep_link_store;
mod daemon_device_frame_store;
mod daemon_device_model_store;
mod daemon_quit_settings_store;
mod daemon_shutdown_stage;
mod daemon_simulator_profile_store;
mod daemon_toolsets_store;
mod dates;
mod device_catalog;
mod file_device_ownership_registry;
mod file_known_device_store;
mod file_physical_device_preferences_store;
mod file_url;
mod following_watch_stream;
mod foundation_json;
mod known_device_tracker;
mod log_follow_controller;
mod physical_device_preferences_controller;
mod screen_stream_controller;
mod screen_stream_interactive_command;
mod screen_stream_pointer_controller;
mod session_hold_controller;
mod state_errors;
mod text;

pub use daemon_application_icon_store::{
    DaemonApplicationIconAsset, DaemonApplicationIconDescriptorResult, DaemonApplicationIconResult,
    DaemonApplicationIconStore,
};
pub use daemon_application_models::{
    CloseObserver, OpenedLogFollow, OpenedSession, ScreenStreamRelease, SessionHoldRelease, SessionHoldReleaseReason,
};
pub use daemon_capture_exports::{
    DaemonCaptureExportJob, DaemonCaptureExportPhase, DaemonCaptureExportStatus, DaemonCaptureExports,
};
pub use daemon_capture_format::{DaemonCaptureFormat, DaemonCaptureId};
pub use daemon_capture_manifest::*;
pub use daemon_capture_settings_store::{CaptureSettings, CaptureSettingsState, DaemonCaptureSettingsStore};
pub use daemon_capture_store::DaemonCaptureStore;
pub use daemon_crash_store::{DaemonCrashExport, DaemonCrashFilter, DaemonCrashStore};
pub use daemon_deep_link_store::{
    DaemonDeepLinkStore, DaemonDeepLinkStoreError, DaemonDeepLinkStoreLimits, MakeUuid, Now,
};
pub use daemon_device_frame_store::{
    DaemonDeviceFrameAsset, DaemonDeviceFrameButton, DaemonDeviceFrameLayer, DaemonDeviceFrameManifest,
    DaemonDeviceFrameResolution, DaemonDeviceFrameStore, DeviceFrameSession,
};
pub use daemon_device_model_store::{
    DaemonDeviceModelChunk, DaemonDeviceModelFile, DaemonDeviceModelFormat, DaemonDeviceModelKind,
    DaemonDeviceModelResolution, DaemonDeviceModelSource, DaemonDeviceModelStore, DeviceModelSession, FileIdentity,
    UnavailableDeviceModelSource,
};
pub use daemon_quit_settings_store::{DaemonQuitSettingsStore, QuitDevicesPolicy, QuitSettings};
pub use daemon_shutdown_stage::DaemonShutdownStage;
pub use daemon_simulator_profile_store::DaemonSimulatorProfileStore;
pub use daemon_toolsets_store::{DaemonToolset, DaemonToolsetsStore, ToolsetSettings};
pub use device_catalog::DeviceCatalog;
pub use file_device_ownership_registry::{
    FileDeviceOwnershipRegistry, FileDeviceOwnershipRegistryConfiguration, HeartbeatReleaseHandler,
};
pub use file_known_device_store::FileKnownDeviceStore;
pub use file_physical_device_preferences_store::FilePhysicalDevicePreferencesStore;
pub use following_watch_stream::{FollowingWatchStream, OpenNextStretch};
pub use known_device_tracker::{DeferredNetworkDevices, DiscoverDevices, ExplainDisconnection, KnownDeviceTracker};
pub use log_follow_controller::LogFollowController;
pub use physical_device_preferences_controller::{
    PhysicalDevicePreferences, PhysicalDevicePreferencesController, PhysicalDevicePreferencesStoring,
};
pub use screen_stream_controller::{ScreenStreamController, ScreenStreamIdentity};
pub use screen_stream_interactive_command::ScreenStreamInteractiveCommand;
pub use session_hold_controller::SessionHoldController;
