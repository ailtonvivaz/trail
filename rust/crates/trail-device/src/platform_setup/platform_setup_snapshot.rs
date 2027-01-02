//! What `/v0/observations` topic `platformSetup` carries: one entry per platform plus the host disk.
//! Nothing here is platform-specific in shape: `platform` is data, steps are a generic list.

use std::sync::Arc;

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use time::OffsetDateTime;
use trail_base::{DevicePlatform, EventStream, TrailError, TrailErrorCode, TrailResult};

use crate::PlatformSetupRunFailure;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PlatformSetupSnapshot {
    pub platforms: Vec<PlatformSetupEntry>,
    pub disk: HostDiskSpace,
}

/// Free space on the volume setup downloads land on.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostDiskSpace {
    pub free_bytes: i64,
    pub volume: String,
}

string_enum! {
    pub enum PlatformSetupStatus {
        Checking = "checking",
        Ready = "ready",
        NeedsAction = "needs_action",
        Unsupported = "unsupported",
    }
}

string_enum! {
    /// Stable reason codes. Text never travels in the contract: clients map codes to their own copy.
    pub enum PlatformSetupReason {
        XcodeNotInstalled = "xcode_not_installed",
        XcodeUnsupported = "xcode_unsupported",
        XcodeNeedsFirstLaunch = "xcode_needs_first_launch",
        MacOsUnsupported = "macos_unsupported",
        RuntimeMissing = "runtime_missing",
        DeviceMissing = "device_missing",
        /// The platform's command-line tools are missing (the Android SDK's `sdkmanager`).
        ToolsMissing = "tools_missing",
        /// The tools are there but older than the system to set up needs (an emulator below the
        /// system image's dependency).
        ToolsOutdated = "tools_outdated",
        /// Windows has no Apple Mobile Device Service, which reaches an iPhone by cable.
        AppleUsbServiceMissing = "apple_usb_service_missing",
        AppleUsbServiceStopped = "apple_usb_service_stopped",
        /// A step needs an administrator and Trail runs where Windows can ask nobody.
        AdministratorUnreachable = "administrator_unreachable",
    }
}

/// The tool that drives the platform (Xcode 27.2, an Android SDK).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PlatformToolchainFact {
    pub name: String,
    pub version: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    /// The oldest version of this toolchain Trail supports (iOS: Xcode 26.2); `None` when the
    /// platform has no minimum.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub minimum_version: Option<String>,
}

impl PlatformToolchainFact {
    pub fn new(name: impl Into<String>, version: impl Into<String>, path: Option<String>) -> Self {
        Self { name: name.into(), version: version.into(), path, minimum_version: None }
    }
}

/// The target system image (iOS 27.2 24B114).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct PlatformSystemFact {
    pub name: String,
    pub version: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub build: Option<String>,
    pub installed: bool,
}

/// The device that exists, or that setup would create.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct PlatformDeviceFact {
    pub name: String,
    /// The model identifier a create call needs (a CoreSimulator device type, an AVD profile).
    #[serde(rename = "modelID", skip_serializing_if = "Option::is_none")]
    pub model_id: Option<String>,
    pub exists: bool,
}

/// A pinned package offered separately from the platform's default setup.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PlatformComponentDistribution {
    pub version: String,
    pub source: String,
    pub license_id: String,
    pub download_bytes: i64,
    pub managed: bool,
}

/// One piece the platform needs, with where it is on this host: `xcode` and `runtime` on iOS,
/// `platform-tools` (the adb) and `emulator` on Android, `apple-usb-service` and `apple-usb-driver`
/// for an iPhone on Windows. The id is a stable code, not text.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct PlatformComponentFact {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub distribution: Option<PlatformComponentDistribution>,
    pub id: String,
    pub installed: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    /// The executable or folder in use (the adb Trail resolved: Homebrew's, the SDK's).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
}

string_enum! {
    pub enum PlatformSetupStepKind {
        Download = "download",
        Install = "install",
        CreateDevice = "create_device",
        Remove = "remove",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum PlatformSetupBlock {
    #[serde(rename = "insufficientDisk")]
    InsufficientDisk {
        #[serde(rename = "needBytes")]
        need_bytes: i64,
        #[serde(rename = "freeBytes")]
        free_bytes: i64,
    },
    #[serde(rename = "toolchain")]
    Toolchain { reason: PlatformSetupReason },
    /// The device a step would replace or modify is in use by someone else.
    #[serde(rename = "deviceInUse")]
    DeviceInUse {
        #[serde(rename = "deviceID")]
        device_id: String,
    },
}

/// A license the user must accept before the platform's packages install.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct PlatformSetupLicense {
    pub id: String,
    pub accepted: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PlatformSetupStep {
    pub kind: PlatformSetupStepKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub download_bytes: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub peak_disk_bytes: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub blocked_by: Option<PlatformSetupBlock>,
    /// The package or component the step works on (an Android SDK package id); `None` when the step
    /// has no component (iOS).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub component: Option<String>,
}

impl PlatformSetupStep {
    pub fn new(kind: PlatformSetupStepKind) -> Self {
        Self { kind, download_bytes: None, peak_disk_bytes: None, blocked_by: None, component: None }
    }
}

string_enum! {
    pub enum PlatformSetupPhase {
        Preparing = "preparing",
        Downloading = "downloading",
        WaitingNetwork = "waiting_network",
        Stalled = "stalled",
        Installing = "installing",
        Creating = "creating",
        Cancelling = "cancelling",
    }
}

string_enum! {
    pub enum PlatformSetupFailureClass {
        Network = "network",
        Server = "server",
        Timeout = "timeout",
        Disk = "disk",
        Tool = "tool",
        /// A downloaded file failed its checksum or signature.
        Integrity = "integrity",
        /// Open app instances use the component.
        InUse = "in_use",
        Unknown = "unknown",
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum PlatformSetupOutcome {
    #[serde(rename = "succeeded")]
    Succeeded {},
    #[serde(rename = "cancelled")]
    Cancelled {},
    #[serde(rename = "failed")]
    Failed {
        #[serde(rename = "_0")]
        class: PlatformSetupFailureClass,
    },
    #[serde(rename = "interrupted")]
    Interrupted {},
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PlatformSetupJobState {
    pub id: String,
    pub platform: DevicePlatform,
    pub steps: Vec<PlatformSetupStepKind>,
    pub phase: PlatformSetupPhase,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub outcome: Option<PlatformSetupOutcome>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bytes_done: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bytes_total: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bytes_per_second: Option<f64>,
    pub consecutive_failures: i64,
    #[serde(with = "crate::dates")]
    pub started_at: OffsetDateTime,
    #[serde(with = "crate::dates")]
    pub updated_at: OffsetDateTime,
    /// Index into `steps` of the step running now; `None` before the first step starts.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub step_index: Option<i64>,
    /// Whether a cancelled or failed run resumes the partial download instead of starting over.
    pub resumable: bool,
    /// Bytes already on disk when the running download resumed; `None` when it started from zero.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bytes_resumed_from: Option<i64>,
    /// The optional component this job installs or removes; `None` for the platform's own setup.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub component: Option<String>,
}

impl PlatformSetupJobState {
    /// A job that has not progressed yet.
    pub fn new(
        id: impl Into<String>,
        platform: DevicePlatform,
        steps: Vec<PlatformSetupStepKind>,
        phase: PlatformSetupPhase,
        started_at: OffsetDateTime,
        updated_at: OffsetDateTime,
    ) -> Self {
        Self {
            id: id.into(),
            platform,
            steps,
            phase,
            outcome: None,
            bytes_done: None,
            bytes_total: None,
            bytes_per_second: None,
            consecutive_failures: 0,
            started_at,
            updated_at,
            step_index: None,
            resumable: false,
            bytes_resumed_from: None,
            component: None,
        }
    }
}

/// A device model a new device can be created from (a CoreSimulator device type, an AVD profile).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct PlatformSetupModel {
    /// What `start` takes as `model`.
    pub id: String,
    pub name: String,
}

/// A system version a new device can run, installed or downloadable.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PlatformSetupSystem {
    /// The version people read (`27.2`, `16`).
    pub version: String,
    /// What `start` takes to pick this system: the iOS runtime build, the Android API level.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub build: Option<String>,
    pub installed: bool,
    /// The download size when it is not installed and the size is known.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub download_bytes: Option<i64>,
    /// Why the toolchain cannot run this system (needs another Xcode); `None` when it can.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub unsupported_reason: Option<PlatformSetupReason>,
    /// The catalog models this system can run; `None` when every model works on it.
    #[serde(rename = "modelIds", skip_serializing_if = "Option::is_none")]
    pub model_ids: Option<Vec<String>>,
}

impl PlatformSetupSystem {
    pub fn new(version: impl Into<String>, installed: bool) -> Self {
        Self {
            version: version.into(),
            build: None,
            installed,
            download_bytes: None,
            unsupported_reason: None,
            model_ids: None,
        }
    }
}

/// What a "new device" sheet offers: the models and the systems, newest first.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct PlatformSetupCatalog {
    pub models: Vec<PlatformSetupModel>,
    pub systems: Vec<PlatformSetupSystem>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PlatformSetupEntry {
    pub platform: DevicePlatform,
    pub status: PlatformSetupStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<PlatformSetupReason>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub toolchain: Option<PlatformToolchainFact>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub system: Option<PlatformSystemFact>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub device: Option<PlatformDeviceFact>,
    pub plan: Vec<PlatformSetupStep>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub job: Option<PlatformSetupJobState>,
    /// The last job of each optional component, which runs beside the platform's own.
    #[serde(rename = "componentJobs", default, skip_serializing_if = "Vec::is_empty")]
    pub component_jobs: Vec<PlatformSetupJobState>,
    /// Licenses the plan needs accepted; empty when none (iOS on a Mac).
    pub licenses: Vec<PlatformSetupLicense>,
    /// The models and systems a new device can be made from; `None` while the toolchain is missing.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub catalog: Option<PlatformSetupCatalog>,
    /// The pieces of the platform and where each one is; empty while the toolchain is unknown.
    pub components: Vec<PlatformComponentFact>,
}

impl PlatformSetupEntry {
    pub fn new(platform: DevicePlatform, status: PlatformSetupStatus) -> Self {
        Self {
            platform,
            status,
            reason: None,
            toolchain: None,
            system: None,
            device: None,
            plan: Vec::new(),
            job: None,
            component_jobs: Vec::new(),
            licenses: Vec::new(),
            catalog: None,
            components: Vec::new(),
        }
    }
}

/// What a provider reports while it runs one step.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct PlatformSetupProgress {
    pub phase: PlatformSetupPhase,
    pub bytes_done: Option<i64>,
    pub bytes_total: Option<i64>,
    /// Set when a download resumed a partial file: the bytes that were already on disk.
    pub resumed_from_bytes: Option<i64>,
}

impl PlatformSetupProgress {
    pub fn new(phase: PlatformSetupPhase) -> Self {
        Self { phase, bytes_done: None, bytes_total: None, resumed_from_bytes: None }
    }
}

/// Inputs of `PlatformSetupProvider::run`, all optional: the provider derives the defaults.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash)]
pub struct PlatformSetupRunInput {
    /// Only the separate, confirmed removal operation can request this.
    pub remove: bool,
    pub build: Option<String>,
    pub device_type_id: Option<String>,
    pub device_name: Option<String>,
    /// The package or component of the step (`PlatformSetupStep.component`).
    pub component: Option<String>,
    /// The license ids the caller accepted for this run.
    pub accepted_licenses: Vec<String>,
    /// The system version to set up (an Android API level, an iOS version); `None` for the default.
    pub system_version: Option<String>,
    /// Component ids to set up alone (`platform-tools`), instead of the platform's whole plan; empty
    /// for the default plan. Never combined with the add-device fields.
    pub components: Vec<String>,
}

impl PlatformSetupRunInput {
    /// Whether the caller asked for one more device of a model, a system or a name, even when the
    /// platform is ready: the plan is then that combination's download, install and create.
    pub fn is_add_device_request(&self) -> bool {
        self.device_type_id.is_some() || self.system_version.is_some() || self.device_name.is_some()
    }
}

/// Where a running step reports its progress.
pub type PlatformSetupProgressSink = Arc<dyn Fn(PlatformSetupProgress) + Send + Sync>;

/// One per platform. Detection is always recomputed (never remembered); dropping the future of `run`
/// cancels it.
#[async_trait]
pub trait PlatformSetupProvider: Send + Sync {
    fn platform(&self) -> DevicePlatform;

    /// A component with its own installer and terms, independent of the default platform plan.
    fn optional_component(&self) -> Option<&'static str> {
        None
    }

    fn provides_license(&self, _id: &str) -> bool {
        false
    }

    /// The entry without a job; the service attaches the job.
    async fn detect(&self) -> PlatformSetupEntry;

    /// The entry for what `start` asked for (a system build, a model, a version) instead of the
    /// platform's default; the service plans from it. Refuse an unavailable request before starting a job.
    async fn detect_requested(&self, _requested: &PlatformSetupRunInput) -> TrailResult<PlatformSetupEntry> {
        Ok(self.detect().await)
    }

    /// Signals that `detect()` may now answer differently.
    fn changes(&self) -> EventStream<()>;

    async fn run(
        &self,
        step: PlatformSetupStepKind,
        input: PlatformSetupRunInput,
        progress: PlatformSetupProgressSink,
    ) -> Result<(), PlatformSetupRunFailure>;

    /// The text of a license `PlatformSetupEntry.licenses` lists. Providers without licenses keep the
    /// default, which answers `target_not_found`.
    async fn license_text(&self, id: &str) -> TrailResult<String> {
        Err(TrailError::new(TrailErrorCode::TargetNotFound, "This platform has no license with that id.")
            .detail("reason", "not_listed")
            .detail("platform", self.platform().as_str())
            .detail("id", id))
    }

    /// Called once after a run the person cancelled (never after a quit, a restart or a failure,
    /// which may resume): drop whatever partial download the provider kept.
    async fn discard_partial_work(&self) {}

    /// Free bytes on the volume this platform's downloads land on, when that is not the host's startup
    /// volume (the Android SDK may live on another disk). `None`: the service uses the startup volume.
    async fn free_disk_bytes(&self) -> Option<i64> {
        None
    }

    /// Called once when a job's whole step sequence ended (success, failure or cancel): drop whatever
    /// the provider kept across steps (an aggregate progress base).
    async fn run_ended(&self) {}

    /// The component ids `start` may ask for alone (`PlatformSetupRunInput.components`); none by
    /// default.
    fn supported_components(&self) -> Vec<String> {
        Vec::new()
    }
}
