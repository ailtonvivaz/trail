//! Protocol metadata, errors, host readiness, devices and Sessions.

use serde::{Deserialize, Serialize};
use trail_base::{DeviceEnvironment, DevicePlatform};
use trail_logging::LogSafe;

use super::{DeviceShellFrameDiagnosis, ProductVersion, ScreenReaderState};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailProtocolVersion {
    pub major: u16,
    pub minor: u16,
}

impl TrailProtocolVersion {
    pub const CURRENT: Self =
        Self { major: trail_api::ProtocolVersion::CURRENT.major, minor: trail_api::ProtocolVersion::CURRENT.minor };
}

impl std::fmt::Display for TrailProtocolVersion {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "{}.{}", self.major, self.minor)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ResponseMetadata {
    #[serde(rename = "protocolVersion")]
    pub protocol_version: TrailProtocolVersion,
    #[serde(rename = "correlationId")]
    pub correlation_id: String,
}

crate::wire_enum! {
    TrailClientKind {
        Cli => "cli",
        Desktop => "desktop",
        Mcp => "mcp",
        // Trail Mobile on iPhone or iPad.
        Remote => "remote",
        Test => "test",
        Unknown => "unknown",
        // The daemon's own work. Only ever read back (a Session's owners); the daemon refuses a
        // request that claims it.
        Daemon => "daemon",
    }
}

crate::wire_enum! {
    TrailClientErrorCode {
        InvalidArgument => "invalid_argument",
        Unauthenticated => "unauthenticated",
        Forbidden => "forbidden",
        ProtocolMismatch => "protocol_mismatch",
        DaemonUnavailable => "daemon_unavailable",
        HostTransportUnavailable => "host_transport_unavailable",
        DeviceNotFound => "device_not_found",
        DeviceAmbiguous => "device_ambiguous",
        DeviceNotReady => "device_not_ready",
        DeviceChanged => "device_changed",
        DeviceIdentityConflict => "device_identity_conflict",
        CapabilityUnavailable => "capability_unavailable",
        ApplicationNotForeground => "application_not_foreground",
        ApplicationContextChanged => "application_context_changed",
        ApplicationNotRunning => "application_not_running",
        ApplicationNotInstalled => "application_not_installed",
        // The target app crashed during the action or wait; details carry `crashId`.
        ApplicationCrashed => "application_crashed",
        // The target app is not responding (Android declared an ANR); details carry `crashId`.
        ApplicationNotResponding => "application_not_responding",
        TargetNotFound => "target_not_found",
        TargetAmbiguous => "target_ambiguous",
        TargetNotActionable => "target_not_actionable",
        InputUnsupported => "input_unsupported",
        ActionOutcomeUnknown => "action_outcome_unknown",
        // A system surface (permission dialog, SpringBoard alert) covers the application and the
        // element target is not in it. Detail `systemOwner` names who draws it. Its elements are in
        // the snapshot; act on one of them. Trail never acts on it by itself.
        SystemOverlayPresent => "system_overlay_present",
        RunnerBuildFailed => "runner_build_failed",
        RunnerInstallFailed => "runner_install_failed",
        RunnerUnavailable => "runner_unavailable",
        RunnerIncompatible => "runner_incompatible",
        UnsupportedCaptureFormat => "unsupported_capture_format",
        // The action needs a Simulator service that is off; it did not run.
        SimulatorFeatureDisabled => "simulator_feature_disabled",
        ScreenReaderStateMismatch => "screen_reader_state_mismatch",
        ClaimConflict => "claim_conflict",
        DeviceControlConflict => "device_control_conflict",
        DeviceInUse => "device_in_use",
        // The operation needs a device this Trail is using: stop that use first.
        DeviceInUseByThisTrail => "device_in_use_by_this_trail",
        // The operation needs the person's confirmation and did not run. Details carry `effect`,
        // `scope` and `summary`.
        ConfirmationRequired => "confirmation_required",
        // A setup needs licenses accepted first; detail `licenses` lists the ids, comma-separated.
        LicenseRequired => "license_required",
        SessionStale => "session_stale",
        ObservationStale => "observation_stale",
        // A scroll found nothing that scrolls.
        ScrollContainerNotFound => "scroll_container_not_found",
        Cancelled => "cancelled",
        Timeout => "timeout",
        Internal => "internal",
    }
}

impl LogSafe for TrailClientErrorCode {
    fn log_text(&self) -> std::borrow::Cow<'static, str> {
        std::borrow::Cow::Borrowed(self.as_str())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailErrorDetail {
    pub key: String,
    pub value: String,
}

impl TrailErrorDetail {
    pub fn new(key: impl Into<String>, value: impl Into<String>) -> Self {
        Self { key: key.into(), value: value.into() }
    }
}

/// An error as a Trail client reports it.
///
/// In a release log it is written as its code: the message and the details can repeat what the app
/// under test showed or what the user typed.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailClientError {
    pub code: TrailClientErrorCode,
    pub message: String,
    pub retryable: bool,
    #[serde(rename = "correlationId")]
    pub correlation_id: String,
    pub details: Vec<TrailErrorDetail>,
    pub causes: Vec<TrailClientErrorCode>,
}

impl TrailClientError {
    /// Not retryable, raised by the client itself, with no details or causes.
    pub fn new(code: TrailClientErrorCode, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            retryable: false,
            correlation_id: "client".to_owned(),
            details: Vec::new(),
            causes: Vec::new(),
        }
    }

    pub fn retryable(mut self, retryable: bool) -> Self {
        self.retryable = retryable;
        self
    }

    pub fn with_correlation_id(mut self, correlation_id: impl Into<String>) -> Self {
        self.correlation_id = correlation_id.into();
        self
    }

    pub fn with_details(mut self, details: Vec<TrailErrorDetail>) -> Self {
        self.details = details;
        self
    }

    /// The value of the first detail with this key.
    pub fn detail(&self, key: &str) -> Option<&str> {
        self.details.iter().find(|detail| detail.key == key).map(|detail| detail.value.as_str())
    }
}

impl std::fmt::Display for TrailClientError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "{}: {}", self.code, self.message)
    }
}

impl std::error::Error for TrailClientError {}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SafeDiagnostic {
    pub code: String,
    pub message: String,
    pub fields: Vec<TrailErrorDetail>,
}

crate::wire_enum! {
    AdapterStatus {
        Ready => "ready",
        Degraded => "degraded",
        Unavailable => "unavailable",
        // Host toolchain absent. Optional platform; never degradation.
        NotConfigured => "notConfigured",
    }
}

crate::wire_enum! {
    /// Why an optional platform is not configured on this host.
    HostPlatformSetupReason {
        XcodeNotInstalled => "xcode_not_installed",
        XcodeUnsupported => "xcode_unsupported",
        MacOsUnsupported => "macos_unsupported",
        AndroidSdkNotFound => "android_sdk_not_found",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct HostPlatformSetup {
    #[serde(rename = "adapterId")]
    pub adapter_id: String,
    pub platform: DevicePlatform,
    pub reason: HostPlatformSetupReason,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AdapterHealth {
    #[serde(rename = "adapterId")]
    pub adapter_id: String,
    pub status: AdapterStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnostic: Option<SafeDiagnostic>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DaemonHealth {
    #[serde(rename = "daemonBootId")]
    pub daemon_boot_id: String,
    pub adapters: Vec<AdapterHealth>,
    pub metadata: ResponseMetadata,
}

crate::wire_enum! {
    HostReadinessStatus {
        Ready => "ready",
        Blocked => "blocked",
        Unavailable => "unavailable",
        // Host toolchain absent. Optional platform; never degradation.
        NotConfigured => "notConfigured",
    }
}

/// The machine-wide payload a toolchain depends on, when it is older than the toolchain itself.
/// Trail reports it and hands over the command; it never runs it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct HostToolchainPayloadSkew {
    #[serde(rename = "installedVersion")]
    pub installed_version: String,
    #[serde(rename = "repairCommand")]
    pub repair_command: String,
}

/// Which toolchain an adapter resolved and how it was picked. Always the ACTIVE one:
/// `developer_dir` or `xcode_select`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostToolchainEvidence {
    /// Stable code for how it was picked: `developer_dir` or `xcode_select`.
    pub selection: String,
    pub path: String,
    pub version: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub build: Option<String>,
    /// Present only when the machine-wide payload is behind this toolchain.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub payload_skew: Option<HostToolchainPayloadSkew>,
    /// The Xcode `xcode-select` / `DEVELOPER_DIR` named that Trail stepped over; only with
    /// `selection == matched_simulator`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selected_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selected_path: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(from = "ProbeSource")]
pub struct HostReadinessProbe {
    #[serde(rename = "adapterId")]
    pub adapter_id: String,
    pub platform: DevicePlatform,
    pub status: HostReadinessStatus,
    #[serde(rename = "availableDeviceCount")]
    pub available_device_count: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnostic: Option<SafeDiagnostic>,
    /// Present exactly when `status` is not configured.
    #[serde(rename = "setupReason", skip_serializing_if = "Option::is_none")]
    pub setup_reason: Option<HostPlatformSetupReason>,
    /// The toolchain this adapter resolved, when it resolved one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub toolchain: Option<HostToolchainEvidence>,
    /// Devices of this platform without their physical shell. A warning only.
    #[serde(rename = "shellFrameAdvisories")]
    pub shell_frame_advisories: Vec<DeviceShellFrameDiagnosis>,
    /// Which kind of device this probe's adapter lists; an absent value reads as simulator (iOS)
    /// or emulator (Android).
    pub environment: DeviceEnvironment,
    /// Host-wide checks of the Doctor, e.g. the adb server.
    #[serde(rename = "hostChecks")]
    pub host_checks: Vec<ReadinessCheck>,
    /// Per-device checks of the physical devices the adapter lists.
    #[serde(rename = "physicalDevices")]
    pub physical_devices: Vec<PhysicalDeviceReadiness>,
}

/// The default environment of a probe that does not name one.
pub fn default_probe_environment(platform: DevicePlatform) -> DeviceEnvironment {
    match platform {
        DevicePlatform::Ios => DeviceEnvironment::Simulator,
        DevicePlatform::Android => DeviceEnvironment::Emulator,
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ProbeSource {
    adapter_id: String,
    platform: DevicePlatform,
    status: HostReadinessStatus,
    available_device_count: i64,
    diagnostic: Option<SafeDiagnostic>,
    setup_reason: Option<HostPlatformSetupReason>,
    toolchain: Option<HostToolchainEvidence>,
    shell_frame_advisories: Option<Vec<DeviceShellFrameDiagnosis>>,
    environment: Option<DeviceEnvironment>,
    host_checks: Option<Vec<ReadinessCheck>>,
    physical_devices: Option<Vec<PhysicalDeviceReadiness>>,
}

impl From<ProbeSource> for HostReadinessProbe {
    fn from(source: ProbeSource) -> Self {
        Self {
            adapter_id: source.adapter_id.clone(),
            platform: source.platform,
            status: source.status,
            available_device_count: source.available_device_count,
            diagnostic: source.diagnostic,
            setup_reason: source.setup_reason,
            toolchain: source.toolchain,
            shell_frame_advisories: source.shell_frame_advisories.unwrap_or_default(),
            environment: source.environment.unwrap_or_else(|| default_probe_environment(source.platform)),
            host_checks: source.host_checks.unwrap_or_default(),
            physical_devices: source.physical_devices.unwrap_or_default(),
        }
    }
}

crate::wire_enum! {
    ReadinessCheckStatus {
        Passed => "passed",
        // Does not stop use, but something works worse until the user acts.
        Attention => "attention",
        // Stops use until the user acts.
        Blocked => "blocked",
        // The check could not be read.
        Unknown => "unknown",
    }
}

/// One read-only check of the Doctor. `diagnostic` is present unless it passed.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ReadinessCheck {
    pub code: String,
    pub status: ReadinessCheckStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnostic: Option<SafeDiagnostic>,
}

/// The Doctor's view of one physical device the adapter lists.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct PhysicalDeviceReadiness {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    pub name: String,
    pub checks: Vec<ReadinessCheck>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostReadinessReport {
    pub can_use_trail: bool,
    /// No platform toolchain is installed: show setup guidance, not degradation.
    pub configuration_required: bool,
    pub probes: Vec<HostReadinessProbe>,
    /// The observations that still read on a timer.
    pub poll_exceptions: Vec<ObservationPollException>,
    pub metadata: ResponseMetadata,
}

/// One last-resort poll of `/v0/observations`: a state no platform signals, read on a timer while
/// somebody subscribes.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ObservationPollException {
    /// Stable identifier, e.g. `metro_start`.
    pub code: String,
    pub topics: Vec<String>,
    pub platforms: Vec<DevicePlatform>,
    pub interval_milliseconds: i64,
    /// Why there is no event.
    pub reason: String,
}

crate::wire_enum! {
    DeviceTransport {
        Usb => "usb",
        Network => "network",
    }
}

/// How the host reaches a physical device. Present when the physical device is connected.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PhysicalDeviceConnection {
    pub transports: Vec<DeviceTransport>,
    pub active_transport: DeviceTransport,
    pub hardware_model: String,
    /// Whether the Wi-Fi connection is set up for this Mac; absent when not known.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub wireless_set_up: Option<bool>,
    /// The device's IP address on the network; absent when not known.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub network_address: Option<String>,
}

crate::wire_enum! {
    /// Whether the host reaches a physical device right now. Virtual devices have none.
    DevicePresence {
        Connected => "connected",
        Disconnected => "disconnected",
    }
}

crate::wire_enum! {
    /// The state a surface shows for a device, derived once by the daemon. Clients render it and
    /// never recompute it from the other fields.
    DeviceDisplayState {
        Starting => "starting",
        Stopping => "stopping",
        Off => "off",
        Disconnected => "disconnected",
        InUseByOtherTrail => "inUseByOtherTrail",
        NeedsAttention => "needsAttention",
        Connected => "connected",
        On => "on",
        // The user asked to use the device and its Session is opening.
        Opening => "opening",
        // The user asked to use the device and its Session is ready.
        InUse => "inUse",
        // The user asked to use the device and Trail is getting its Session back.
        Reconnecting => "reconnecting",
        // The user asked to use the device and its Session cannot open.
        Failed => "failed",
    }
}

crate::wire_enum! {
    /// Where a device stands on the use axis.
    DeviceUsageState {
        Free => "free",
        Opening => "opening",
        InUse => "inUse",
        Reconnecting => "reconnecting",
        Failed => "failed",
    }
}

/// A client (CLI, MCP, Desktop) using a device, as listed in `DeviceUsage::clients`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DeviceUsageClient {
    /// `cli`, `mcp` or `desktop`.
    pub kind: String,
    #[serde(rename = "instanceId")]
    pub instance_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    /// Holds a lease now (a command or a stream is running); false while the client is only present
    /// during the 15 second grace after its last lease.
    pub active: bool,
}

impl DeviceUsageClient {
    /// Whether stopping the use of a device interrupts a client of this kind (CLI, Desktop and MCP
    /// share this rule). The presence of a CLI is residual (an agent runs the CLI once per command,
    /// and the person's own finished command stays present for 15 seconds), so a CLI counts only
    /// while it holds a lease: a follow, observe or stream in progress. An agent over MCP counts
    /// while present. Desktop windows are the person's own and never count. A kind this build does
    /// not know (a newer client) is external, so it counts like a CLI: only while it holds a lease.
    pub fn kind_interrupts_when_use_stops(kind: &str, active: bool) -> bool {
        match kind {
            "mcp" => true,
            "desktop" => false,
            _ => active,
        }
    }

    pub fn interrupts_when_use_stops(&self) -> bool {
        Self::kind_interrupts_when_use_stops(&self.kind, self.active)
    }
}

/// What the daemon was asked to do with a device and what its Session does about it. `requested`
/// lives in the daemon's memory only.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceUsage {
    pub state: DeviceUsageState,
    pub requested: bool,
    /// Finite operations running on the device's Session now; they never change `state`.
    pub active_operations: i64,
    /// Why `state` is failed: an error code (`TrailClientErrorCode` raw value).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub failure_code: Option<String>,
    /// The failure's `reason` detail when it named one (`runner_not_starting`), worded by clients.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub failure_reason: Option<String>,
    pub clients: Vec<DeviceUsageClient>,
}

impl DeviceUsage {
    /// Not in use and not requested.
    pub fn free() -> Self {
        Self {
            state: DeviceUsageState::Free,
            requested: false,
            active_operations: 0,
            failure_code: None,
            failure_reason: None,
            clients: Vec::new(),
        }
    }

    /// An agent (MCP) or a CLI with an operation in progress also uses the device: stopping use
    /// interrupts what it is doing.
    pub fn has_agent_or_cli_client(&self) -> bool {
        self.clients.iter().any(DeviceUsageClient::interrupts_when_use_stops)
    }
}

/// The answer to `use_device`: the device's use once it is in use or failed.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DeviceUseReceipt {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    pub usage: DeviceUsage,
    pub metadata: ResponseMetadata,
}

/// The answer to `release_device`; `released` is false when no use request stood.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DeviceUseReleaseReceipt {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    pub released: bool,
    pub metadata: ResponseMetadata,
}

/// The daemon-wide settings of physical devices.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PhysicalDevicePreferences {
    /// Plugging a device turns its Wi-Fi debugging on. Off by default.
    pub turn_on_wireless_when_plugged: bool,
}

crate::wire_enum! {
    DeviceObservedState {
        Stopped => "stopped",
        Started => "started",
        Transitioning => "transitioning",
        Unavailable => "unavailable",
        Unknown => "unknown",
    }
}

crate::wire_enum! {
    SessionReadiness {
        NotProbed => "notProbed",
        Probing => "probing",
        Ready => "ready",
        Failed => "failed",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DeviceDescriptor {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    pub reference: String,
    pub platform: DevicePlatform,
    pub environment: DeviceEnvironment,
    pub name: String,
    pub runtime: String,
    /// The platform's identifier of the hardware model (iOS device type, Android
    /// `hw.device.name`); absent when the platform does not say. Clients pick artwork and 3D models
    /// by it, never by `name`.
    #[serde(rename = "hardwareModel", skip_serializing_if = "Option::is_none")]
    pub hardware_model: Option<String>,
    /// The commercial name of the model ("iPhone 15 Pro", "Pixel 8"); absent when no catalog names
    /// it. Show `hardware_model` then, never `name`.
    #[serde(rename = "modelName", skip_serializing_if = "Option::is_none")]
    pub model_name: Option<String>,
    /// The maker as the platform reports it (`samsung`, `Xiaomi` for Redmi and POCO too, `Apple`);
    /// absent when it does not say (simulators, emulators).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub manufacturer: Option<String>,
    #[serde(rename = "observedState")]
    pub observed_state: DeviceObservedState,
    #[serde(rename = "bootIdentity", skip_serializing_if = "Option::is_none")]
    pub boot_identity: Option<String>,
    #[serde(rename = "sessionReadiness")]
    pub session_readiness: SessionReadiness,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnostic: Option<SafeDiagnostic>,
    /// The device's screen reader, in the device list only and only for a device with a ready
    /// Session.
    #[serde(rename = "screenReader", skip_serializing_if = "Option::is_none")]
    pub screen_reader: Option<ScreenReaderState>,
    /// Present when the physical device is connected; a remembered device that is not has none.
    #[serde(rename = "physicalConnection", skip_serializing_if = "Option::is_none")]
    pub physical_connection: Option<PhysicalDeviceConnection>,
    #[serde(rename = "observedMonotonicNanoseconds")]
    pub observed_monotonic_nanoseconds: u64,
    /// The other Trail on this Mac that holds the device (device catalog only); absent when the
    /// device is free or this daemon's own.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub holder: Option<TrailDeviceHolder>,
    /// Physical devices only: connected, or a remembered device that is not.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub presence: Option<DevicePresence>,
    /// True once Trail remembers the device (always for a virtual one).
    #[serde(rename = "known")]
    pub is_known: bool,
    /// Unix milliseconds the daemon last saw the physical device connected; only for a remembered
    /// device that is not connected.
    #[serde(rename = "lastSeenMilliseconds", skip_serializing_if = "Option::is_none")]
    pub last_seen_milliseconds: Option<i64>,
    /// The transport the physical device was last reached through.
    #[serde(rename = "lastTransport", skip_serializing_if = "Option::is_none")]
    pub last_transport: Option<DeviceTransport>,
    /// What to show for the device.
    #[serde(rename = "displayState", skip_serializing_if = "Option::is_none")]
    pub display_state: Option<DeviceDisplayState>,
    /// The use axis; absent outside the device list and the `devices` topic.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub usage: Option<DeviceUsage>,
}

impl DeviceDescriptor {
    /// The model every surface shows for the device: its commercial name, else the platform's
    /// identifier (`iPhone16,1`, `pixel_8`); absent when neither is known. Never the device's
    /// `name`, which is the user's own label.
    pub fn shown_model(&self) -> Option<&str> {
        self.model_name.as_deref().or(self.hardware_model.as_deref())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceList {
    pub devices: Vec<DeviceDescriptor>,
    pub diagnostics: Vec<SafeDiagnostic>,
    /// Optional platforms skipped because their toolchain is absent (informational).
    pub not_configured: Vec<HostPlatformSetup>,
    /// No platform toolchain is installed: setup guidance, not degradation.
    pub configuration_required: bool,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceStartReceipt {
    pub device: DeviceDescriptor,
    pub already_started: bool,
    pub metadata: ResponseMetadata,
}

/// The Trail on this Mac that drives a device: what `device_in_use` names, and what a take over
/// took the device from.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailDeviceHolder {
    #[serde(rename = "processID")]
    pub process_id: i32,
    /// The holding daemon's data folder, which tells one Trail from another.
    #[serde(rename = "dataHome")]
    pub data_home: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub executable: Option<String>,
    #[serde(rename = "buildIdentity", skip_serializing_if = "Option::is_none")]
    pub build_identity: Option<String>,
    /// Wall-clock milliseconds since 1970 when it took the device.
    #[serde(rename = "sinceMilliseconds")]
    pub since_milliseconds: i64,
}

impl TrailDeviceHolder {
    /// The holder a `device_in_use` error names, `None` for any other error.
    pub fn in_use(error: &TrailClientError) -> Option<Self> {
        if error.code != TrailClientErrorCode::DeviceInUse {
            return None;
        }
        Some(Self {
            process_id: error.detail("holderProcessId").and_then(|value| value.parse().ok()).unwrap_or(0),
            data_home: error.detail("holderDataHome").unwrap_or("").to_owned(),
            executable: error.detail("holderExecutable").map(str::to_owned),
            build_identity: error.detail("holderBuild").map(str::to_owned),
            since_milliseconds: error.detail("holderSince").and_then(|value| value.parse().ok()).unwrap_or(0),
        })
    }
}

/// A device taken over from another Trail on this Mac.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DeviceTakeOverReceipt {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    /// Who had the device; absent when nobody else did.
    #[serde(rename = "previousHolder", skip_serializing_if = "Option::is_none")]
    pub previous_holder: Option<TrailDeviceHolder>,
    pub metadata: ResponseMetadata,
}

/// A device prepared and reconnected.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DevicePrepareReceipt {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    pub metadata: ResponseMetadata,
}

/// A device removed from what Trail remembers.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DeviceForgetReceipt {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    pub metadata: ResponseMetadata,
}

/// A virtual device the daemon turned off (when it was on) and deleted.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DeviceDeleteReceipt {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    pub metadata: ResponseMetadata,
}

/// A device restarted by the daemon: its Session was retired and it booted again.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceRestartReceipt {
    pub device: DeviceDescriptor,
    /// True when the device was stopped, so it was only started.
    pub was_stopped: bool,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceStopReceipt {
    pub device: DeviceDescriptor,
    pub already_stopped: bool,
    pub metadata: ResponseMetadata,
}

crate::wire_enum! {
    SessionState {
        Creating => "creating",
        Ready => "ready",
        Retiring => "retiring",
        Quarantined => "quarantined",
    }
}

crate::wire_enum! {
    SessionHealth {
        Healthy => "healthy",
        Degraded => "degraded",
        Failed => "failed",
        Unknown => "unknown",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SessionOwner {
    #[serde(rename = "ownerId")]
    pub owner_id: String,
    #[serde(rename = "clientKind")]
    pub client_kind: TrailClientKind,
    #[serde(rename = "clientInstanceId")]
    pub client_instance_id: String,
    pub operation: String,
    #[serde(rename = "correlationId")]
    pub correlation_id: String,
    #[serde(rename = "acquiredMonotonicNanoseconds")]
    pub acquired_monotonic_nanoseconds: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SessionClaim {
    #[serde(rename = "claimId")]
    pub claim_id: String,
    pub kind: String,
    #[serde(rename = "ownerId")]
    pub owner_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SessionSnapshot {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    #[serde(rename = "daemonBootId")]
    pub daemon_boot_id: String,
    pub generation: u64,
    #[serde(rename = "bootIdentity", skip_serializing_if = "Option::is_none")]
    pub boot_identity: Option<String>,
    pub state: SessionState,
    pub readiness: SessionReadiness,
    pub owners: Vec<SessionOwner>,
    pub claims: Vec<SessionClaim>,
    pub refcount: i64,
    pub health: SessionHealth,
    #[serde(rename = "createdMonotonicNanoseconds")]
    pub created_monotonic_nanoseconds: u64,
    #[serde(rename = "idleSinceMonotonicNanoseconds", skip_serializing_if = "Option::is_none")]
    pub idle_since_monotonic_nanoseconds: Option<u64>,
    #[serde(rename = "lastFailure", skip_serializing_if = "Option::is_none")]
    pub last_failure: Option<TrailClientErrorCode>,
    #[serde(rename = "staleReleaseCount")]
    pub stale_release_count: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SessionList {
    pub sessions: Vec<SessionSnapshot>,
    pub metadata: ResponseMetadata,
}

crate::wire_enum! {
    /// Whether the device's lock screen holds the Session back.
    ///
    /// Locked: the lock screen shows. Screenshots, the screen stream and tap, type and key input
    /// work, so the owner can unlock it privately; what needs the unlocked device fails with
    /// `device_not_ready` and reason `device_locked`. Unlocking: just unlocked, Trail is preparing
    /// it; retry in a few seconds. Unlocked: fully usable. Trail never unlocks a device by itself.
    DeviceLockState {
        Locked => "locked",
        Unlocking => "unlocking",
        Unlocked => "unlocked",
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionProbeResult {
    pub session: SessionSnapshot,
    pub released: bool,
    #[serde(serialize_with = "crate::numbers")]
    pub round_trip_milliseconds: f64,
    /// Absent when the platform has no lock that holds a Session back.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub device_lock: Option<DeviceLockState>,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DaemonShutdownResult {
    pub accepted: bool,
    #[serde(rename = "daemonBootId")]
    pub daemon_boot_id: String,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct RunningDaemon {
    #[serde(rename = "daemonBootId")]
    pub daemon_boot_id: String,
    #[serde(rename = "pid")]
    pub process_id: i32,
    #[serde(rename = "baseURL")]
    pub base_url: String,
    #[serde(rename = "protocolVersion")]
    pub protocol_version: TrailProtocolVersion,
    #[serde(rename = "productVersion", skip_serializing_if = "Option::is_none")]
    pub product_version: Option<ProductVersion>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub executable: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum DaemonStatus {
    #[serde(rename = "stopped")]
    Stopped {},
    #[serde(rename = "running")]
    Running {
        #[serde(rename = "_0")]
        daemon: RunningDaemon,
    },
    #[serde(rename = "indeterminate")]
    Indeterminate {
        #[serde(rename = "_0")]
        reason: String,
    },
}

crate::wire_enum! {
    SessionHoldReleaseReason {
        ClientRequest => "clientRequest",
        Disconnected => "disconnected",
        Cancelled => "cancelled",
        DaemonShutdown => "daemonShutdown",
        Invalidated => "invalidated",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum SessionHoldEvent {
    #[serde(rename = "acquired")]
    Acquired {
        sequence: u64,
        #[serde(rename = "correlationID")]
        correlation_id: String,
        session: Box<SessionSnapshot>,
    },
    #[serde(rename = "released")]
    Released {
        sequence: u64,
        #[serde(rename = "correlationID")]
        correlation_id: String,
        #[serde(rename = "deviceID")]
        device_id: String,
        #[serde(rename = "sessionID")]
        session_id: String,
        reason: SessionHoldReleaseReason,
    },
}
