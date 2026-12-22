//! The read-only answer to "can this host use each platform?".

use serde::{Deserialize, Serialize};
use trail_base::{
    DeviceEnvironment, DeviceNamespace, DevicePlatform, TrailError, TrailErrorCode, TrailResult,
};


use crate::device::device_models::platform_order;
use crate::{DeviceShellFrameDiagnosis, 
    DeviceDescriptor, DeviceObservedState, DiagnosticField, HostPlatformSetup,
    HostPlatformSetupReason, PhysicalDeviceReadiness, ReadinessCheck, SafeDiagnostic,
};

string_enum! {
    pub enum HostReadinessStatus {
        Ready = "ready",
        Blocked = "blocked",
        Unavailable = "unavailable",
        /// The platform's toolchain is absent. Optional platform; informational only.
        NotConfigured = "notConfigured",
    }
}

/// A host-wide payload that is older than the toolchain driving it.
///
/// Some of what a toolchain needs is installed outside it, machine-wide, and a second toolchain's
/// installer can replace it with an older copy. The toolchain then looks healthy while half of what
/// it drives is missing. Trail reports this and hands over the command; it never runs it, because
/// the cure needs administrator rights and changes the machine for every other tool too.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostToolchainPayloadSkew {
    /// The installed payload's own version.
    pub installed_version: String,
    /// What the user can run to put the active toolchain's payload back.
    pub repair_command: String,
}

/// Which toolchain a host platform resolved, and how it was picked.
///
/// A host can have more than one toolchain installed, so "which one won, and why" is the first
/// thing a toolchain bug needs. Without it the answer is a ghost hunt.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostToolchainEvidence {
    /// Stable code for how the toolchain was picked. The iOS adapter publishes `developer_dir` or
    /// `xcode_select`: the active toolchain, never one Trail went looking for.
    pub selection: String,
    /// Where it lives, e.g. an Xcode's developer directory.
    pub path: String,
    /// Its version as the toolchain reports it, e.g. `27.2`.
    pub version: String,
    /// Its build identifier, when the toolchain publishes one, e.g. `27B48`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub build: Option<String>,
    /// Present only when the machine-wide payload is behind this toolchain.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub payload_skew: Option<HostToolchainPayloadSkew>,
    /// The version of the Xcode `xcode-select` / `DEVELOPER_DIR` named that Trail stepped over.
    /// Present only with `selection == matched_simulator`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selected_version: Option<String>,
    /// Where the stepped-over Xcode lives. Present only with `selection == matched_simulator`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selected_path: Option<String>,
}

impl HostToolchainEvidence {
    pub fn new(
        selection: impl Into<String>,
        path: impl Into<String>,
        version: impl Into<String>,
    ) -> Self {
        Self {
            selection: selection.into(),
            path: path.into(),
            version: version.into(),
            build: None,
            payload_skew: None,
            selected_version: None,
            selected_path: None,
        }
    }
}

/// What a [`HostReadinessProbe`] is made from.
#[derive(Debug, Clone)]
pub struct HostReadinessProbeInit {
    pub adapter_id: String,
    pub platform: DevicePlatform,
    /// `None` derives the virtual environment of `platform` (simulator on iOS, emulator on
    /// Android); a physical adapter passes `Physical` (factories derive it from the namespace).
    pub environment: Option<DeviceEnvironment>,
    pub status: HostReadinessStatus,
    pub available_device_count: i64,
    pub diagnostic: Option<SafeDiagnostic>,
    pub setup_reason: Option<HostPlatformSetupReason>,
    pub toolchain: Option<HostToolchainEvidence>,
    pub shell_frame_advisories: Vec<DeviceShellFrameDiagnosis>,
    pub host_checks: Vec<ReadinessCheck>,
    pub physical_devices: Vec<PhysicalDeviceReadiness>,
}

impl HostReadinessProbeInit {
    pub fn new(
        adapter_id: impl Into<String>,
        platform: DevicePlatform,
        status: HostReadinessStatus,
        available_device_count: i64,
    ) -> Self {
        Self {
            adapter_id: adapter_id.into(),
            platform,
            environment: None,
            status,
            available_device_count,
            diagnostic: None,
            setup_reason: None,
            toolchain: None,
            shell_frame_advisories: Vec::new(),
            host_checks: Vec::new(),
            physical_devices: Vec::new(),
        }
    }
}

/// One provider-owned, read-only observation of whether its host platform can be used.
///
/// A probe may execute bounded discovery commands, but it never starts a virtual device or acquires
/// a `DeviceSession`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", try_from = "HostReadinessProbeFields")]
#[non_exhaustive]
pub struct HostReadinessProbe {
    #[serde(rename = "adapterID")]
    pub adapter_id: String,
    pub platform: DevicePlatform,
    pub status: HostReadinessStatus,
    pub available_device_count: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnostic: Option<SafeDiagnostic>,
    /// Present exactly when `status == NotConfigured`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub setup_reason: Option<HostPlatformSetupReason>,
    /// The toolchain this adapter resolved, when it resolved one. Absent in any status where there
    /// is nothing to name.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub toolchain: Option<HostToolchainEvidence>,
    /// Devices of this platform without their physical shell, with why and whether Trail can repair
    /// it. A warning only: it never changes `status`.
    pub shell_frame_advisories: Vec<DeviceShellFrameDiagnosis>,
    /// Which kind of device this probe's adapter lists.
    pub environment: DeviceEnvironment,
    /// Host-wide checks of the Doctor (e.g. the adb server), in a stable order.
    pub host_checks: Vec<ReadinessCheck>,
    /// Per-device checks, only for a physical adapter.
    pub physical_devices: Vec<PhysicalDeviceReadiness>,
}

/// Lists that older encodings leave out read as empty.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct HostReadinessProbeFields {
    #[serde(rename = "adapterID")]
    adapter_id: String,
    platform: DevicePlatform,
    environment: Option<DeviceEnvironment>,
    status: HostReadinessStatus,
    available_device_count: i64,
    diagnostic: Option<SafeDiagnostic>,
    setup_reason: Option<HostPlatformSetupReason>,
    toolchain: Option<HostToolchainEvidence>,
    shell_frame_advisories: Option<Vec<DeviceShellFrameDiagnosis>>,
    host_checks: Option<Vec<ReadinessCheck>>,
    physical_devices: Option<Vec<PhysicalDeviceReadiness>>,
}

impl TryFrom<HostReadinessProbeFields> for HostReadinessProbe {
    type Error = String;

    fn try_from(fields: HostReadinessProbeFields) -> Result<Self, String> {
        Self::new(HostReadinessProbeInit {
            adapter_id: fields.adapter_id,
            platform: fields.platform,
            environment: fields.environment,
            status: fields.status,
            available_device_count: fields.available_device_count,
            diagnostic: fields.diagnostic,
            setup_reason: fields.setup_reason,
            toolchain: fields.toolchain,
            shell_frame_advisories: fields.shell_frame_advisories.unwrap_or_default(),
            host_checks: fields.host_checks.unwrap_or_default(),
            physical_devices: fields.physical_devices.unwrap_or_default(),
        })
        .map_err(|error| error.message)
    }
}

impl HostReadinessProbe {
    pub fn new(init: HostReadinessProbeInit) -> TrailResult<Self> {
        let environment = init.environment.unwrap_or(match init.platform {
            DevicePlatform::Ios => DeviceEnvironment::Simulator,
            DevicePlatform::Android => DeviceEnvironment::Emulator,
        });
        let invalid = |message: &str| TrailError::new(TrailErrorCode::InvalidArgument, message);
        if environment != DeviceEnvironment::Physical && !init.physical_devices.is_empty() {
            return Err(
                invalid("Per-device readiness is only for a physical host probe.")
                    .detail("adapterId", &init.adapter_id),
            );
        }
        if (init.status == HostReadinessStatus::NotConfigured) != init.setup_reason.is_some() {
            return Err(invalid(
                "A setup reason is required exactly for a not-configured host probe.",
            )
            .detail("adapterId", &init.adapter_id));
        }
        if init.adapter_id.is_empty() {
            return Err(invalid("Host readiness adapter ID must not be empty."));
        }
        if init.available_device_count < 0 {
            return Err(invalid("Host readiness device count must not be negative.")
                .detail("adapterId", &init.adapter_id));
        }
        match init.status {
            HostReadinessStatus::Ready => {
                if init.available_device_count == 0 || init.diagnostic.is_some() {
                    return Err(
                        invalid("A ready host probe requires devices and no diagnostic.")
                            .detail("adapterId", &init.adapter_id),
                    );
                }
            }
            HostReadinessStatus::Blocked
            | HostReadinessStatus::Unavailable
            | HostReadinessStatus::NotConfigured => {
                if init.available_device_count != 0 || init.diagnostic.is_none() {
                    return Err(invalid(
                        "A non-ready host probe requires a diagnostic and no available devices.",
                    )
                    .detail("adapterId", &init.adapter_id));
                }
            }
        }
        let mut advisories = init.shell_frame_advisories;
        advisories.retain(DeviceShellFrameDiagnosis::needs_attention);
        Ok(Self {
            adapter_id: init.adapter_id,
            platform: init.platform,
            status: init.status,
            available_device_count: init.available_device_count,
            diagnostic: init.diagnostic,
            setup_reason: init.setup_reason,
            toolchain: init.toolchain,
            shell_frame_advisories: advisories,
            environment,
            host_checks: init.host_checks,
            physical_devices: init.physical_devices,
        })
    }

    pub fn discovery(
        adapter_id: &str,
        namespace: DeviceNamespace,
        devices: &[DeviceDescriptor],
        evidence: HostReadinessEvidence,
    ) -> TrailResult<Self> {
        let available = devices
            .iter()
            .filter(|device| device.observed_state != DeviceObservedState::Unavailable)
            .count();
        let available = i64::try_from(available).unwrap_or(i64::MAX);
        let mut init = HostReadinessProbeInit {
            environment: Some(namespace.environment()),
            toolchain: evidence.toolchain,
            host_checks: evidence.host_checks,
            physical_devices: evidence.physical_devices,
            ..HostReadinessProbeInit::new(
                adapter_id,
                namespace.platform(),
                HostReadinessStatus::Ready,
                available,
            )
        };
        if available > 0 {
            init.shell_frame_advisories = evidence.shell_frame_advisories;
            return Self::new(init);
        }
        let adapter_field = DiagnosticField::new("adapterId", adapter_id);
        init.status = HostReadinessStatus::Blocked;
        init.diagnostic = Some(if namespace.environment() == DeviceEnvironment::Physical {
            if devices.is_empty() {
                SafeDiagnostic::new(
                    "physical_device_none_connected",
                    "No physical device is connected with USB debugging or over Wi-Fi.",
                    vec![
                        adapter_field,
                        // After a restart the phone stays off the USB bus until its first unlock,
                        // and the platform tools cannot see that.
                        DiagnosticField::new("hint", "usb_debugging"),
                        DiagnosticField::new("hint", "unlock_after_restart"),
                    ],
                )
            } else {
                SafeDiagnostic::new(
                    "physical_device_not_ready",
                    "A physical device is connected, but none of them can be used yet.",
                    vec![adapter_field],
                )
            }
        } else {
            SafeDiagnostic::new(
                "host_platform_has_no_devices",
                "No usable virtual devices are configured for this host platform.",
                vec![adapter_field],
            )
        });
        Self::new(init)
    }

    pub fn not_configured(setup: &HostPlatformSetup) -> TrailResult<Self> {
        Self::new(HostReadinessProbeInit {
            diagnostic: Some(setup.diagnostic()),
            setup_reason: Some(setup.reason),
            ..HostReadinessProbeInit::new(
                &setup.adapter_id,
                setup.platform,
                HostReadinessStatus::NotConfigured,
                0,
            )
        })
    }

    pub fn unavailable(
        adapter_id: &str,
        namespace: DeviceNamespace,
        diagnostic: SafeDiagnostic,
        toolchain: Option<HostToolchainEvidence>,
        host_checks: Vec<ReadinessCheck>,
    ) -> TrailResult<Self> {
        Self::new(HostReadinessProbeInit {
            environment: Some(namespace.environment()),
            diagnostic: Some(diagnostic),
            toolchain,
            host_checks,
            ..HostReadinessProbeInit::new(
                adapter_id,
                namespace.platform(),
                HostReadinessStatus::Unavailable,
                0,
            )
        })
    }
}

/// What an adapter read besides its devices, for [`HostReadinessProbe::discovery`].
#[derive(Debug, Clone, Default)]
pub struct HostReadinessEvidence {
    pub toolchain: Option<HostToolchainEvidence>,
    pub shell_frame_advisories: Vec<DeviceShellFrameDiagnosis>,
    pub host_checks: Vec<ReadinessCheck>,
    pub physical_devices: Vec<PhysicalDeviceReadiness>,
}

/// A state the platform does not signal, so its observation reads it on a timer: a last-resort
/// poll, named in the log and in the Doctor. Every other observation follows a platform event and
/// keeps only a safety read as a net.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ObservationPollException {
    /// Stable identifier, e.g. `metro_start`.
    pub code: String,
    /// The `/v0/observations` topics that read on this timer.
    pub topics: Vec<String>,
    /// The platforms where the exception holds.
    pub platforms: Vec<DevicePlatform>,
    /// How often the state is read while somebody subscribes.
    pub interval_milliseconds: i64,
    /// Why there is no event: what changes without telling Trail.
    pub reason: String,
}

/// Canonical, provider-neutral Doctor result. Session activity remains exclusively in
/// `SessionSnapshot`/`SessionList`; readiness does not duplicate Runtime ownership state.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct HostReadinessReport {
    pub can_use_trail: bool,
    /// No platform toolchain is installed at all: setup guidance, not degradation.
    pub configuration_required: bool,
    pub probes: Vec<HostReadinessProbe>,
    /// The observations that still read on a timer. Informational: it never changes
    /// `can_use_trail`.
    pub poll_exceptions: Vec<ObservationPollException>,
}

impl HostReadinessReport {
    pub fn new(
        mut probes: Vec<HostReadinessProbe>,
        poll_exceptions: Vec<ObservationPollException>,
    ) -> Self {
        probes.sort_by(|a, b| {
            (platform_order(a.platform), &a.adapter_id)
                .cmp(&(platform_order(b.platform), &b.adapter_id))
        });
        Self {
            can_use_trail: probes
                .iter()
                .any(|probe| probe.status == HostReadinessStatus::Ready),
            configuration_required: !probes.is_empty()
                && probes
                    .iter()
                    .all(|probe| probe.status == HostReadinessStatus::NotConfigured),
            probes,
            poll_exceptions,
        }
    }
}
