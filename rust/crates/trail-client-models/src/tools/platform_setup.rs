//! Platform setup: what each platform needs before it has a device (iOS: the Xcode toolchain, the
//! Simulator runtime, a simulator) and the daemon-owned job that gets it there. One document for
//! the Desktop, the CLI and the MCP; changes arrive on the `platformSetup` topic. Text never
//! travels: clients map the codes to their own copy.

use serde::{Deserialize, Serialize};
use time::OffsetDateTime;
use trail_api as api;

use crate::{DevicePlatform, Timestamp, TrailClientError, TrailClientErrorCode, invalid_output};

crate::wire_enum! {
    TrailPlatformSetupStatus {
        Checking => "checking",
        Ready => "ready",
        NeedsAction => "needs_action",
        Unsupported => "unsupported",
    }
}

crate::wire_enum! {
    TrailPlatformSetupReason {
        XcodeNotInstalled => "xcode_not_installed",
        XcodeUnsupported => "xcode_unsupported",
        XcodeNeedsFirstLaunch => "xcode_needs_first_launch",
        MacOsUnsupported => "macos_unsupported",
        RuntimeMissing => "runtime_missing",
        DeviceMissing => "device_missing",
        ToolsMissing => "tools_missing",
        ToolsOutdated => "tools_outdated",
        AppleUsbServiceMissing => "apple_usb_service_missing",
        AppleUsbServiceStopped => "apple_usb_service_stopped",
        AdministratorUnreachable => "administrator_unreachable",
    }
}

crate::wire_enum! {
    TrailPlatformSetupStepKind {
        Download => "download",
        Install => "install",
        CreateDevice => "create_device",
        Remove => "remove",
    }
}

crate::wire_enum! {
    TrailPlatformSetupPhase {
        Preparing => "preparing",
        Downloading => "downloading",
        WaitingNetwork => "waiting_network",
        Stalled => "stalled",
        Installing => "installing",
        Creating => "creating",
        Cancelling => "cancelling",
    }
}

crate::wire_enum! {
    TrailPlatformSetupFailureClass {
        Network => "network",
        Server => "server",
        Timeout => "timeout",
        Disk => "disk",
        Tool => "tool",
        Integrity => "integrity",
        // Open app instances use the component.
        InUse => "in_use",
        Unknown => "unknown",
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum TrailPlatformSetupOutcome {
    #[serde(rename = "succeeded")]
    Succeeded {},
    #[serde(rename = "cancelled")]
    Cancelled {},
    #[serde(rename = "failed")]
    Failed {
        #[serde(rename = "_0")]
        class: TrailPlatformSetupFailureClass,
    },
    #[serde(rename = "interrupted")]
    Interrupted {},
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum TrailPlatformSetupBlock {
    #[serde(rename = "insufficientDisk")]
    InsufficientDisk {
        #[serde(rename = "needBytes")]
        need_bytes: i64,
        #[serde(rename = "freeBytes")]
        free_bytes: i64,
    },
    #[serde(rename = "toolchain")]
    Toolchain { reason: TrailPlatformSetupReason },
    #[serde(rename = "deviceInUse")]
    DeviceInUse {
        #[serde(rename = "deviceID")]
        device_id: String,
    },
}

/// A license the person accepts before the platform's packages install.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailPlatformSetupLicense {
    pub id: String,
    pub accepted: bool,
}

/// The text of one license, to show before accepting.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailPlatformSetupLicenseText {
    pub id: String,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailPlatformToolchain {
    pub name: String,
    pub version: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    /// The oldest version Trail supports (iOS: Xcode 26.2); `None` when the platform has no
    /// minimum.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub minimum_version: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailPlatformSystem {
    pub name: String,
    pub version: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub build: Option<String>,
    pub installed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailPlatformSetupDevice {
    pub name: String,
    #[serde(rename = "modelID", skip_serializing_if = "Option::is_none")]
    pub model_id: Option<String>,
    pub exists: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailPlatformSetupStep {
    pub kind: TrailPlatformSetupStepKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub download_bytes: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub peak_disk_bytes: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub blocked_by: Option<TrailPlatformSetupBlock>,
    /// The package or component the step works on (an Android SDK package id); `None` on iOS.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub component: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailPlatformSetupJob {
    pub id: String,
    pub platform: DevicePlatform,
    pub steps: Vec<TrailPlatformSetupStepKind>,
    pub phase: TrailPlatformSetupPhase,
    /// `None` while the job runs.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub outcome: Option<TrailPlatformSetupOutcome>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bytes_done: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bytes_total: Option<i64>,
    /// Only after a steady window of progress.
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "crate::numbers")]
    pub bytes_per_second: Option<f64>,
    pub consecutive_failures: i64,
    pub started_at: Timestamp,
    pub updated_at: Timestamp,
    /// Index into `steps` of the running step; `None` before the first step starts.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub step_index: Option<i64>,
    /// Whether a cancelled or failed run resumes the partial download.
    pub resumable: bool,
    /// Bytes already on disk when the running download resumed; `None` when it started from zero.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bytes_resumed_from: Option<i64>,
    /// The optional component this job installs or removes; `None` for the platform's own setup.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub component: Option<String>,
}

/// A device model a new device can be made from.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailPlatformSetupModel {
    /// What picks it when a setup starts.
    pub id: String,
    pub name: String,
}

/// A system version a new device can run, installed or downloadable.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailPlatformSetupSystem {
    pub version: String,
    /// What picks it when a setup starts: the iOS runtime build (`build`), the Android API level
    /// (`systemVersion`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub build: Option<String>,
    pub installed: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub download_bytes: Option<i64>,
    /// Why the toolchain cannot run it (needs another Xcode); `None` when it can.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub unsupported_reason: Option<TrailPlatformSetupReason>,
    /// The catalog models this system can run; `None` when every model works on it.
    #[serde(rename = "modelIds", skip_serializing_if = "Option::is_none")]
    pub model_ids: Option<Vec<String>>,
}

/// What a new-device sheet offers, newest first.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailPlatformSetupCatalog {
    pub models: Vec<TrailPlatformSetupModel>,
    pub systems: Vec<TrailPlatformSetupSystem>,
}

/// An optional package that Trail can install on this host.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailComponentDistribution {
    pub version: String,
    pub source: String,
    #[serde(rename = "licenseID")]
    pub license_id: String,
    pub download_bytes: i64,
    pub managed: bool,
}

/// One piece of the platform and where it is on this Mac (`xcode`, `runtime`, `platform-tools`,
/// `emulator`); the `platform-tools` path is the adb in use.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailPlatformComponent {
    pub id: String,
    pub installed: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub distribution: Option<TrailComponentDistribution>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailPlatformSetupEntry {
    pub platform: DevicePlatform,
    pub status: TrailPlatformSetupStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<TrailPlatformSetupReason>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub toolchain: Option<TrailPlatformToolchain>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub system: Option<TrailPlatformSystem>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub device: Option<TrailPlatformSetupDevice>,
    /// What a start would do now, in order; empty when ready.
    pub plan: Vec<TrailPlatformSetupStep>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub job: Option<TrailPlatformSetupJob>,
    /// The last job of each optional component, which runs beside the platform's own.
    #[serde(rename = "componentJobs", default, skip_serializing_if = "Vec::is_empty")]
    pub component_jobs: Vec<TrailPlatformSetupJob>,
    /// Licenses the plan needs accepted; empty when none.
    pub licenses: Vec<TrailPlatformSetupLicense>,
    /// The models and systems a new device can be made from; `None` while the toolchain is
    /// missing.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub catalog: Option<TrailPlatformSetupCatalog>,
    /// Optional components may be available even when the platform toolchain is missing.
    pub components: Vec<TrailPlatformComponent>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailPlatformSetupDisk {
    pub free_bytes: i64,
    pub volume: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailPlatformSetupSnapshot {
    pub platforms: Vec<TrailPlatformSetupEntry>,
    pub disk: TrailPlatformSetupDisk,
}

/// Why the setup state could not be read: the daemon's code and message when it answered, else a
/// fixed sentence. Never the raw error of the transport, which can carry paths or addresses.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailPlatformSetupUnavailable {
    pub code: String,
    pub message: String,
}

impl TrailPlatformSetupUnavailable {
    /// For a failure that is not an error the daemon or the client reported.
    pub fn unreadable() -> Self {
        Self {
            code: TrailClientErrorCode::Internal.as_str().to_owned(),
            message: "The setup state could not be read.".to_owned(),
        }
    }
}

impl From<&TrailClientError> for TrailPlatformSetupUnavailable {
    /// The code and the first non-empty line of the message, at most 200 characters.
    fn from(error: &TrailClientError) -> Self {
        let line = error
            .message
            .split(['\n', '\u{B}', '\u{C}', '\r', '\u{85}', '\u{2028}', '\u{2029}'])
            .find(|line| !line.is_empty())
            .unwrap_or_default();
        Self { code: error.code.as_str().to_owned(), message: line.chars().take(200).collect() }
    }
}

/// The platform as a request names it.
fn wire_platform(platform: DevicePlatform) -> api::DevicePlatform {
    match platform {
        DevicePlatform::Ios => api::DevicePlatform::Ios,
        DevicePlatform::Android => api::DevicePlatform::Android,
    }
}

fn device_platform(platform: api::DevicePlatform) -> DevicePlatform {
    match platform {
        api::DevicePlatform::Ios => DevicePlatform::Ios,
        api::DevicePlatform::Android => DevicePlatform::Android,
    }
}

/// The value a wire enum stands for, or the answer is refused naming `field`.
fn known<T>(value: Option<T>, field: &str) -> Result<T, TrailClientError> {
    value.ok_or_else(|| invalid_output(field))
}

fn milliseconds(value: i64, field: &str) -> Result<Timestamp, TrailClientError> {
    OffsetDateTime::from_unix_timestamp_nanos(i128::from(value) * 1_000_000)
        .map(Timestamp)
        .map_err(|_| invalid_output(field))
}

impl TryFrom<api::PlatformSetupResponse> for TrailPlatformSetupSnapshot {
    type Error = TrailClientError;

    fn try_from(source: api::PlatformSetupResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            platforms: source.platforms.into_iter().map(TryInto::try_into).collect::<Result<_, _>>()?,
            disk: TrailPlatformSetupDisk { free_bytes: source.disk.free_bytes, volume: source.disk.volume },
        })
    }
}

impl TryFrom<api::PlatformSetupEntry> for TrailPlatformSetupEntry {
    type Error = TrailClientError;

    fn try_from(source: api::PlatformSetupEntry) -> Result<Self, Self::Error> {
        let platform = device_platform(source.platform);
        let status = known(TrailPlatformSetupStatus::from_raw(source.status.as_str()), "platformSetup.platform")?;
        let reason = source
            .reason
            .map(|reason| known(TrailPlatformSetupReason::from_raw(reason.as_str()), "platformSetup.reason"))
            .transpose()?;
        Ok(Self {
            platform,
            status,
            reason,
            toolchain: source.toolchain.map(|toolchain| TrailPlatformToolchain {
                name: toolchain.name,
                version: toolchain.version,
                path: toolchain.path,
                minimum_version: toolchain.minimum_version,
            }),
            system: source.system.map(|system| TrailPlatformSystem {
                name: system.name,
                version: system.version,
                build: system.build,
                installed: system.installed,
            }),
            device: source.device.map(|device| TrailPlatformSetupDevice {
                name: device.name,
                model_id: device.model_id,
                exists: device.exists,
            }),
            plan: source.plan.into_iter().map(TryInto::try_into).collect::<Result<_, _>>()?,
            job: source.job.map(TryInto::try_into).transpose()?,
            component_jobs: source
                .component_jobs
                .unwrap_or_default()
                .into_iter()
                .map(TryInto::try_into)
                .collect::<Result<_, _>>()?,
            licenses: source
                .licenses
                .unwrap_or_default()
                .into_iter()
                .map(|license| TrailPlatformSetupLicense { id: license.id, accepted: license.accepted })
                .collect(),
            catalog: source.catalog.map(TryInto::try_into).transpose()?,
            components: source
                .components
                .unwrap_or_default()
                .into_iter()
                .map(|component| TrailPlatformComponent {
                    id: component.id,
                    installed: component.installed,
                    version: component.version,
                    path: component.path,
                    distribution: component.distribution.map(|package| TrailComponentDistribution {
                        version: package.version,
                        source: package.source,
                        license_id: package.license_id,
                        download_bytes: package.download_bytes,
                        managed: package.managed,
                    }),
                })
                .collect(),
        })
    }
}

impl TryFrom<api::PlatformSetupCatalog> for TrailPlatformSetupCatalog {
    type Error = TrailClientError;

    fn try_from(source: api::PlatformSetupCatalog) -> Result<Self, Self::Error> {
        Ok(Self {
            models: source
                .models
                .into_iter()
                .map(|model| TrailPlatformSetupModel { id: model.id, name: model.name })
                .collect(),
            systems: source
                .systems
                .into_iter()
                .map(|system| {
                    let unsupported_reason = system
                        .unsupported_reason
                        .map(|reason| {
                            known(
                                TrailPlatformSetupReason::from_raw(reason.as_str()),
                                "platformSetup.catalog.unsupportedReason",
                            )
                        })
                        .transpose()?;
                    Ok(TrailPlatformSetupSystem {
                        version: system.version,
                        build: system.build,
                        installed: system.installed,
                        download_bytes: system.download_bytes,
                        unsupported_reason,
                        model_ids: system.model_ids,
                    })
                })
                .collect::<Result<_, TrailClientError>>()?,
        })
    }
}

impl TryFrom<api::PlatformSetupStep> for TrailPlatformSetupStep {
    type Error = TrailClientError;

    fn try_from(source: api::PlatformSetupStep) -> Result<Self, Self::Error> {
        let kind = known(TrailPlatformSetupStepKind::from_raw(source.kind.as_str()), "platformSetup.step.kind")?;
        Ok(Self {
            kind,
            download_bytes: source.download_bytes,
            peak_disk_bytes: source.peak_disk_bytes,
            blocked_by: source.blocked_by.map(TryInto::try_into).transpose()?,
            component: source.component,
        })
    }
}

impl TryFrom<api::PlatformSetupBlock> for TrailPlatformSetupBlock {
    type Error = TrailClientError;

    fn try_from(source: api::PlatformSetupBlock) -> Result<Self, Self::Error> {
        match source.kind.as_str() {
            "insufficient_disk" => {
                let (Some(need_bytes), Some(free_bytes)) = (source.need_bytes, source.free_bytes) else {
                    return Err(invalid_output("platformSetup.blockedBy"));
                };
                Ok(Self::InsufficientDisk { need_bytes, free_bytes })
            }
            "toolchain" => {
                let reason = known(
                    source.reason.and_then(|reason| TrailPlatformSetupReason::from_raw(reason.as_str())),
                    "platformSetup.blockedBy.reason",
                )?;
                Ok(Self::Toolchain { reason })
            }
            "device_in_use" => {
                let device_id = known(source.device_id, "platformSetup.blockedBy.deviceId")?;
                Ok(Self::DeviceInUse { device_id })
            }
            _ => Err(invalid_output("platformSetup.blockedBy.kind")),
        }
    }
}

impl TryFrom<api::PlatformSetupJob> for TrailPlatformSetupJob {
    type Error = TrailClientError;

    fn try_from(source: api::PlatformSetupJob) -> Result<Self, Self::Error> {
        let platform = device_platform(source.platform);
        let phase = known(TrailPlatformSetupPhase::from_raw(source.phase.as_str()), "platformSetup.job")?;
        let steps = source
            .steps
            .iter()
            .map(|step| known(TrailPlatformSetupStepKind::from_raw(step.as_str()), "platformSetup.job.steps"))
            .collect::<Result<_, _>>()?;
        let outcome = job_outcome(source.outcome, source.failure_class)?;
        Ok(Self {
            id: source.id,
            platform,
            steps,
            phase,
            outcome,
            bytes_done: source.bytes_done,
            bytes_total: source.bytes_total,
            bytes_per_second: source.bytes_per_second,
            consecutive_failures: source.consecutive_failures,
            started_at: milliseconds(source.started_at_milliseconds, "platformSetup.job")?,
            updated_at: milliseconds(source.updated_at_milliseconds, "platformSetup.job")?,
            step_index: source.step_index,
            resumable: source.resumable.unwrap_or(false),
            bytes_resumed_from: source.bytes_resumed_from,
            component: source.component,
        })
    }
}

fn job_outcome(
    outcome: Option<api::PlatformSetupOutcome>,
    failure_class: Option<api::PlatformSetupFailureClass>,
) -> Result<Option<TrailPlatformSetupOutcome>, TrailClientError> {
    let Some(outcome) = outcome else {
        return Ok(None);
    };
    Ok(Some(match outcome.as_str() {
        "succeeded" => TrailPlatformSetupOutcome::Succeeded {},
        "cancelled" => TrailPlatformSetupOutcome::Cancelled {},
        "interrupted" => TrailPlatformSetupOutcome::Interrupted {},
        "failed" => {
            let class = known(
                failure_class.and_then(|class| TrailPlatformSetupFailureClass::from_raw(class.as_str())),
                "platformSetup.job.failureClass",
            )?;
            TrailPlatformSetupOutcome::Failed { class }
        }
        _ => return Err(invalid_output("platformSetup.job.outcome")),
    }))
}

impl From<api::PlatformSetupLicenseResponse> for TrailPlatformSetupLicenseText {
    fn from(source: api::PlatformSetupLicenseResponse) -> Self {
        Self { id: source.id, text: source.text }
    }
}

/// What starting a platform's plan asks for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrailPlatformSetupStart {
    pub platform: DevicePlatform,
    /// Without it the daemon refuses with `confirmation_required` and the plan in the details.
    pub confirm: bool,
    pub build: Option<String>,
    pub model: Option<String>,
    pub accepted_licenses: Vec<String>,
    pub system_version: Option<String>,
    pub device_name: Option<String>,
    /// Sets up only the requested pieces, such as `platform-tools` or `app-instance`.
    pub components: Vec<String>,
}

impl TrailPlatformSetupStart {
    /// A start of the whole plan with nothing chosen.
    pub fn new(platform: DevicePlatform, confirm: bool) -> Self {
        Self {
            platform,
            confirm,
            build: None,
            model: None,
            accepted_licenses: Vec::new(),
            system_version: None,
            device_name: None,
            components: Vec::new(),
        }
    }
}

impl From<TrailPlatformSetupStart> for api::PlatformSetupStartRequest {
    fn from(source: TrailPlatformSetupStart) -> Self {
        let listed = |list: Vec<String>| (!list.is_empty()).then_some(list);
        Self {
            platform: wire_platform(source.platform),
            confirm: source.confirm,
            build: source.build,
            model: source.model,
            accepted_licenses: listed(source.accepted_licenses),
            system_version: source.system_version,
            device_name: source.device_name,
            components: listed(source.components),
        }
    }
}

/// Only managed components have a removal request.
pub fn platform_component_removal_request(
    platform: DevicePlatform,
    component: String,
    confirm: bool,
) -> api::PlatformComponentRemovalRequest {
    api::PlatformComponentRemovalRequest { platform: wire_platform(platform), component, confirm }
}

/// The request that cancels the running job of the platform, or of one of its optional components.
pub fn platform_setup_cancel_request(
    platform: DevicePlatform,
    component: Option<String>,
) -> api::PlatformSetupCancelRequest {
    api::PlatformSetupCancelRequest { platform: wire_platform(platform), component }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Document {
        reason: &'static str,
        outcome: Option<&'static str>,
        failure_class: Option<&'static str>,
        phase: &'static str,
        block_kind: &'static str,
        extras: bool,
    }

    impl Default for Document {
        fn default() -> Self {
            Self {
                reason: "runtime_missing",
                outcome: None,
                failure_class: None,
                phase: "downloading",
                block_kind: "insufficient_disk",
                extras: false,
            }
        }
    }

    fn map(document: Document) -> Result<TrailPlatformSetupSnapshot, TrailClientError> {
        let Document { reason, outcome, failure_class, phase, block_kind, extras } = document;
        let mut job = format!(
            r#""id":"job-1","platform":"ios","steps":["download","install","create_device"],
            "phase":"{phase}","bytesDone":5,"bytesTotal":10,"bytesPerSecond":2.5,
            "consecutiveFailures":1,"startedAtMilliseconds":1800000000250,
            "updatedAtMilliseconds":1800000060500"#
        );
        if let Some(outcome) = outcome {
            job.push_str(&format!(r#","outcome":"{outcome}""#));
        }
        if let Some(class) = failure_class {
            job.push_str(&format!(r#","failureClass":"{class}""#));
        }
        let (mut licenses, mut component) = ("", "");
        if extras {
            job.push_str(r#","stepIndex":1,"resumable":true,"bytesResumedFrom":4"#);
            licenses = r#","licenses":[{"id":"android-sdk-license","accepted":false}],
                "components":[{"id":"platform-tools","installed":true,"version":"37.0.1",
                "path":"/opt/homebrew/bin/adb"},{"id":"emulator","installed":false}]"#;
            component = r#","component":"platform-tools""#;
        }
        let data = format!(
            r#"{{"platforms":[{{"platform":"ios","status":"needs_action","reason":"{reason}",
              "toolchain":{{"name":"Xcode","version":"27.2","path":"/Applications/Xcode.app"}},
              "system":{{"name":"iOS","version":"27.2","build":"24B114","installed":false}},
              "device":{{"name":"iPhone 18 Pro","modelId":"type","exists":false}},
              "plan":[{{"kind":"download","downloadBytes":9,"peakDiskBytes":12,
                "blockedBy":{{"kind":"{block_kind}","needBytes":12,"freeBytes":9,
                "reason":"xcode_unsupported","deviceId":"emulator-5554"}}{component}}},
                {{"kind":"create_device"}}],
              "job":{{{job}}}{licenses}}}],
              "disk":{{"freeBytes":9,"volume":"/"}},
              "metadata":{{"protocolVersion":{{"major":0,"minor":1}},"correlationId":"c"}}}}"#
        );
        serde_json::from_str::<api::PlatformSetupResponse>(&data).expect("a contract document").try_into()
    }

    fn first(document: Document) -> TrailPlatformSetupEntry {
        map(document).unwrap().platforms.remove(0)
    }

    #[test]
    fn a_running_job_and_its_plan_map_to_the_public_model() {
        let snapshot = map(Document::default()).unwrap();
        assert_eq!(snapshot.disk, TrailPlatformSetupDisk { free_bytes: 9, volume: "/".to_owned() });
        let entry = &snapshot.platforms[0];
        assert_eq!(entry.platform, DevicePlatform::Ios);
        assert_eq!(entry.status, TrailPlatformSetupStatus::NeedsAction);
        assert_eq!(entry.reason, Some(TrailPlatformSetupReason::RuntimeMissing));
        assert_eq!(entry.toolchain.as_ref().unwrap().version, "27.2");
        assert!(!entry.system.as_ref().unwrap().installed);
        assert_eq!(entry.device.as_ref().unwrap().model_id.as_deref(), Some("type"));
        let kinds: Vec<_> = entry.plan.iter().map(|step| step.kind).collect();
        assert_eq!(kinds, [TrailPlatformSetupStepKind::Download, TrailPlatformSetupStepKind::CreateDevice]);
        assert_eq!(
            entry.plan[0].blocked_by,
            Some(TrailPlatformSetupBlock::InsufficientDisk { need_bytes: 12, free_bytes: 9 })
        );
        let job = entry.job.as_ref().unwrap();
        assert_eq!(job.phase, TrailPlatformSetupPhase::Downloading);
        assert_eq!(job.outcome, None);
        assert_eq!(job.bytes_per_second, Some(2.5));
        assert_eq!(job.started_at.0.unix_timestamp_nanos(), 1_800_000_000_250_000_000);
    }

    #[test]
    fn every_reason_phase_and_failure_class_is_in_the_contract() {
        for reason in TrailPlatformSetupReason::ALL {
            let entry = first(Document { reason: reason.as_str(), ..Document::default() });
            assert_eq!(entry.reason, Some(*reason));
        }
        for phase in TrailPlatformSetupPhase::ALL {
            let entry = first(Document { phase: phase.as_str(), ..Document::default() });
            assert_eq!(entry.job.unwrap().phase, *phase);
        }
        for class in TrailPlatformSetupFailureClass::ALL {
            let entry =
                first(Document { outcome: Some("failed"), failure_class: Some(class.as_str()), ..Document::default() });
            assert_eq!(entry.job.unwrap().outcome, Some(TrailPlatformSetupOutcome::Failed { class: *class }));
        }
        for (wire, expected) in [
            ("succeeded", TrailPlatformSetupOutcome::Succeeded {}),
            ("cancelled", TrailPlatformSetupOutcome::Cancelled {}),
            ("interrupted", TrailPlatformSetupOutcome::Interrupted {}),
        ] {
            let entry = first(Document { outcome: Some(wire), ..Document::default() });
            assert_eq!(entry.job.unwrap().outcome, Some(expected));
        }
        let entry = first(Document { block_kind: "toolchain", ..Document::default() });
        assert_eq!(
            entry.plan[0].blocked_by,
            Some(TrailPlatformSetupBlock::Toolchain { reason: TrailPlatformSetupReason::XcodeUnsupported })
        );
    }

    #[test]
    fn licenses_components_step_index_and_resume_fields_map_and_default() {
        let plain = first(Document::default());
        assert!(plain.licenses.is_empty());
        assert!(plain.components.is_empty());
        assert_eq!(plain.plan[0].component, None);
        let job = plain.job.unwrap();
        assert_eq!((job.step_index, job.resumable, job.bytes_resumed_from), (None, false, None));

        let entry = first(Document { extras: true, ..Document::default() });
        assert_eq!(
            entry.licenses,
            [TrailPlatformSetupLicense { id: "android-sdk-license".to_owned(), accepted: false }]
        );
        assert_eq!(entry.plan[0].component.as_deref(), Some("platform-tools"));
        assert_eq!(
            entry.components,
            [
                TrailPlatformComponent {
                    id: "platform-tools".to_owned(),
                    installed: true,
                    version: Some("37.0.1".to_owned()),
                    path: Some("/opt/homebrew/bin/adb".to_owned()),
                    distribution: None,
                },
                TrailPlatformComponent {
                    id: "emulator".to_owned(),
                    installed: false,
                    version: None,
                    path: None,
                    distribution: None
                },
            ]
        );
        let job = entry.job.unwrap();
        assert_eq!((job.step_index, job.resumable, job.bytes_resumed_from), (Some(1), true, Some(4)));

        let entry = first(Document { block_kind: "device_in_use", ..Document::default() });
        assert_eq!(
            entry.plan[0].blocked_by,
            Some(TrailPlatformSetupBlock::DeviceInUse { device_id: "emulator-5554".to_owned() })
        );
    }

    #[test]
    fn a_failed_outcome_without_its_class_is_a_protocol_mismatch() {
        let error = map(Document { outcome: Some("failed"), ..Document::default() }).unwrap_err();
        assert_eq!(error.code, TrailClientErrorCode::ProtocolMismatch);
        assert_eq!(error.detail("field"), Some("platformSetup.job.failureClass"));
    }

    #[test]
    fn enums_with_values_print_under_their_case_name() {
        assert_eq!(
            serde_json::to_string(&[
                TrailPlatformSetupOutcome::Succeeded {},
                TrailPlatformSetupOutcome::Failed { class: TrailPlatformSetupFailureClass::Disk },
            ])
            .unwrap(),
            r#"[{"succeeded":{}},{"failed":{"_0":"disk"}}]"#
        );
        assert_eq!(
            serde_json::to_string(&TrailPlatformSetupBlock::DeviceInUse { device_id: "d".to_owned() }).unwrap(),
            r#"{"deviceInUse":{"deviceID":"d"}}"#
        );
    }

    #[test]
    fn an_unavailable_state_keeps_the_first_line_of_the_error() {
        let error = TrailClientError::new(TrailClientErrorCode::Timeout, format!("\n{}\nsecond", "a".repeat(250)));
        let unavailable = TrailPlatformSetupUnavailable::from(&error);
        assert_eq!(unavailable.code, "timeout");
        assert_eq!(unavailable.message, "a".repeat(200));
    }

    #[test]
    fn removal_request_preserves_an_unconfirmed_choice() {
        let request = platform_component_removal_request(DevicePlatform::Android, "app-instance".into(), false);
        assert_eq!(
            serde_json::to_value(request).unwrap(),
            serde_json::json!({"platform":"android", "component":"app-instance", "confirm":false})
        );
    }

    #[test]
    fn optional_package_is_independent_of_the_installed_version() {
        let wire: api::PlatformSetupEntry = serde_json::from_value(serde_json::json!({
            "platform":"android", "status":"ready", "plan":[],
            "components":[{"id":"app-instance", "installed":true, "version":"1.0",
                "distribution":{"version":"1.1", "source":"https://example.com/package", "licenseId":"terms",
                    "downloadBytes":5_000_000_000_i64, "managed":true}}]
        }))
        .unwrap();
        let entry = TrailPlatformSetupEntry::try_from(wire).unwrap();
        assert_eq!(
            serde_json::to_value(entry.components).unwrap(),
            serde_json::json!([{"id":"app-instance", "installed":true, "version":"1.0",
                "distribution":{"version":"1.1", "source":"https://example.com/package", "licenseID":"terms",
                    "downloadBytes":5_000_000_000_i64, "managed":true}}])
        );
    }

    #[test]
    fn a_start_request_omits_empty_lists() {
        let request = api::PlatformSetupStartRequest::from(TrailPlatformSetupStart::new(DevicePlatform::Android, true));
        assert_eq!(
            serde_json::to_value(&request).unwrap(),
            serde_json::json!({"platform": "android", "confirm": true})
        );
    }
}
