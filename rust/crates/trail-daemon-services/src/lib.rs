//! What the Trail daemon keeps on disk and the services around it, independent of the wire: the
//! settings and libraries of its data folder, the crash collection, the gallery of Captures and the
//! controllers that run over a Session.

#![forbid(unsafe_code)]

mod atomic_file;
pub use atomic_file::write as write_atomically;
mod daemon_action_batch_controller;
mod daemon_application_icon_store;
mod daemon_application_models;
mod daemon_capture_exports;
mod daemon_capture_format;
mod daemon_capture_manifest;
mod daemon_capture_media;
mod daemon_capture_settings_store;
mod daemon_capture_store;
mod daemon_crash_monitor;
mod daemon_crash_store;
mod daemon_deep_link_store;
mod daemon_device_frame_store;
mod daemon_device_model_store;
mod daemon_location_trip_controller;
mod daemon_location_trip_path_state;
mod daemon_quit_settings_store;
mod daemon_shutdown_stage;
mod daemon_simulator_profile_store;
mod daemon_still_stretches;
mod daemon_toolsets_store;
mod daemon_video_captions;
mod daemon_video_capture_controller;
mod daemon_video_speech_recorder;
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
mod network_event_stream_controller;
mod physical_device_preferences_controller;
mod screen_open;
mod screen_stream_controller;
mod screen_stream_interactive_command;
mod screen_stream_pointer_controller;
mod session_hold_controller;
mod shared_ios_device_list;
mod state_errors;
mod text;
mod web_mirror_service;

pub use daemon_action_batch_controller::{DaemonActionBatchController, DaemonActionBatchEntry};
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
pub use daemon_capture_media::{
    CaptureFoldPanel, CaptureFoldPose, CaptureImageScene, CaptureMediaCodec, CaptureMediaError, CaptureShell,
    CaptureShellLayer, CaptureShellRole, CaptureStillnessSegment, CaptureStyle, CaptureVideoAudio, CaptureVideoSegment,
    CaptureVideoSource, DaemonCaptureMedia, PlainVideoExport,
};
pub use daemon_capture_settings_store::{CaptureSettings, CaptureSettingsState, DaemonCaptureSettingsStore};
pub use daemon_capture_store::DaemonCaptureStore;
pub use daemon_crash_monitor::{
    CrashApplicationsLookup, CrashGenerationsSource, DaemonCrashEvidenceProvider, DaemonCrashGuardedOutcome,
    DaemonCrashMonitor,
};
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
pub use daemon_location_trip_controller::{
    DaemonLocationTripControl, DaemonLocationTripController, LocationTripRuntime, PublishLocationTrip,
};
pub use daemon_location_trip_path_state::DaemonLocationTripPathState;
pub use daemon_quit_settings_store::{DaemonQuitSettingsStore, QuitDevicesPolicy, QuitSettings};
pub use daemon_shutdown_stage::DaemonShutdownStage;
pub use daemon_simulator_profile_store::DaemonSimulatorProfileStore;
pub use daemon_still_stretches::DaemonStillStretches;
pub use daemon_toolsets_store::{DaemonToolset, DaemonToolsetsStore, ToolsetSettings};
pub use daemon_video_captions::DaemonVideoCaptions;
pub use daemon_video_capture_controller::{DaemonVideoCaptureController, VideoCaptureSession, VideoCaptureSessions};
pub use daemon_video_speech_recorder::{DaemonVideoSpeechRecorder, ReadScreenReaderSpeech, WriteScreenVideoEvent};
pub use device_catalog::{DeviceCatalog, DevicesInUse, ForeignDeviceInventory};
pub use file_device_ownership_registry::{
    FileDeviceOwnershipRegistry, FileDeviceOwnershipRegistryConfiguration, HeartbeatReleaseHandler,
};
pub use file_known_device_store::FileKnownDeviceStore;
pub use file_physical_device_preferences_store::FilePhysicalDevicePreferencesStore;
pub use following_watch_stream::{FollowingWatchStream, OpenNextStretch};
pub use known_device_tracker::{DeferredNetworkDevices, DiscoverDevices, ExplainDisconnection, KnownDeviceTracker};
pub use log_follow_controller::LogFollowController;
pub use network_event_stream_controller::{
    NetworkEventStreamController, NetworkEventStreamOpened, NetworkEventStreamRelease,
};
pub use physical_device_preferences_controller::{
    PhysicalDevicePreferences, PhysicalDevicePreferencesController, PhysicalDevicePreferencesStoring,
};
pub use screen_open::{ScreenOpenFailure, open_screen_with_usb_recovery};
pub use screen_stream_controller::{ScreenStreamController, ScreenStreamIdentity};
pub use screen_stream_interactive_command::ScreenStreamInteractiveCommand;
pub use session_hold_controller::SessionHoldController;
pub use shared_ios_device_list::{SharedIosDevice, SharedIosDeviceList, SharedListRecordingKnownDeviceStore};
pub use web_mirror_service::{
    UnavailableWebMirrorListener, WEB_MIRROR_PORT_IN_USE_REASON, WebMirrorIssue, WebMirrorListening, WebMirrorService,
    WebMirrorSnapshot,
};
