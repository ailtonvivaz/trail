//! Why a device has, or lacks, its physical shell, and what a repair would write.

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, EventStream, TrailError, TrailErrorCode, TrailResult};

string_enum! {
    /// Why a device has, or lacks, its physical shell, read from host metadata alone.
    ///
    /// The codes are stable: every surface (Desktop, CLI, MCP, Doctor) shows the same answer.
    pub enum DeviceShellFrameState {
        /// The device declares a shell and its layout is on this host.
        Available = "available",
        /// The person turned the frame off (Android Studio's "Enable device frame" unchecked:
        /// `skin.path=_no_skin` or a bare resolution). A choice, never advised or repaired.
        FrameDisabled = "frameDisabled",
        /// The device declares no shell (an Android AVD created by `avdmanager` has no
        /// `skin.path`).
        SkinNotDeclared = "skinNotDeclared",
        /// The device declares a shell whose folder has no layout on this host.
        SkinPathMissing = "skinPathMissing",
        /// The device has no hardware profile to pick a shell by (no `hw.device.name`).
        NoHardwareProfile = "noHardwareProfile",
        /// The device's configuration could not be read.
        ConfigUnreadable = "configUnreadable",
    }
}

string_enum! {
    /// Why a device without a shell cannot be repaired by Trail on this host.
    pub enum DeviceShellFrameUnrepairableReason {
        /// The artwork for the device's hardware profile is not installed on this host.
        SkinNotOnThisMac = "skinNotOnThisMac",
        /// Without a hardware profile there is no artwork to point at.
        NoHardwareProfile = "noHardwareProfile",
        /// The configuration could not be read, so it is not rewritten either.
        ConfigUnreadable = "configUnreadable",
    }
}

/// What a repair would write, shown before anything is written.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceShellFrameRepairPlan {
    /// The configuration file the repair rewrites.
    pub config_path: String,
    /// The lines the configuration ends with, in order (`key=value`).
    pub lines: Vec<String>,
    /// The shell folder the lines point at.
    pub skin_path: String,
    /// Present when `skin_path` is not on this host yet: the pinned public folder of Android
    /// Studio's art (AOSP) the repair copies into `skin_path` first. Trail's own mirror already
    /// downloads it on demand, without a repair.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub art_source: Option<String>,
}

/// One device's shell diagnosis. `repair` and `unrepairable_reason` are both absent exactly when
/// the shell is available or deliberately disabled (`needs_attention` is false).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct DeviceShellFrameDiagnosis {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    pub state: DeviceShellFrameState,
    /// The platform's hardware profile the shell is picked by (`hw.device.name`), when declared.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hardware_model: Option<String>,
    /// The shell path the device declares, when it declares one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub declared_skin_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub repair: Option<DeviceShellFrameRepairPlan>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub unrepairable_reason: Option<DeviceShellFrameUnrepairableReason>,
}

impl DeviceShellFrameDiagnosis {
    pub fn new(
        device_id: DeviceId,
        state: DeviceShellFrameState,
        hardware_model: Option<String>,
        declared_skin_path: Option<String>,
        repair: Option<DeviceShellFrameRepairPlan>,
        unrepairable_reason: Option<DeviceShellFrameUnrepairableReason>,
    ) -> TrailResult<Self> {
        let invalid = |message: &str| {
            Err(TrailError::new(TrailErrorCode::InvalidArgument, message).detail("deviceId", device_id.as_str()))
        };
        match state {
            DeviceShellFrameState::Available | DeviceShellFrameState::FrameDisabled => {
                if repair.is_some() || unrepairable_reason.is_some() {
                    return invalid(
                        "An available or deliberately disabled shell has neither a repair nor an unrepairable reason.",
                    );
                }
            }
            DeviceShellFrameState::SkinNotDeclared
            | DeviceShellFrameState::SkinPathMissing
            | DeviceShellFrameState::NoHardwareProfile
            | DeviceShellFrameState::ConfigUnreadable => {
                if repair.is_none() == unrepairable_reason.is_none() {
                    return invalid("A missing shell has exactly one of a repair or an unrepairable reason.");
                }
            }
        }
        Ok(Self { device_id, state, hardware_model, declared_skin_path, repair, unrepairable_reason })
    }

    /// The configuration lacks a usable shell and the person did not choose that: worth a Doctor
    /// advisory, because the platform's own window (the Android Emulator's) shows no frame.
    #[must_use]
    pub fn needs_attention(&self) -> bool {
        !matches!(self.state, DeviceShellFrameState::Available | DeviceShellFrameState::FrameDisabled)
    }

    /// Trail shows the frame: the declared shell is there, or the shell for the hardware profile is
    /// on this host or downloadable (the one a repair would point at), which Trail uses on its own
    /// without writing anything. The repair then only matters for the platform's own window. A plan
    /// with `art_source` shows it only once that art is downloaded (never offline).
    #[must_use]
    pub fn trail_shows_frame(&self) -> bool {
        self.state == DeviceShellFrameState::Available || self.repair.is_some()
    }
}

/// The outcome of a repair request.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct DeviceShellFrameRepairResult {
    /// The diagnosis after the request: `available` once applied.
    pub diagnosis: DeviceShellFrameDiagnosis,
    /// True only when the configuration was rewritten. False for an unconfirmed request (the plan
    /// is in `diagnosis.repair`) and for a shell that was already available.
    pub applied: bool,
    /// The untouched copy of the configuration taken before rewriting it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub backup_path: Option<String>,
}

impl DeviceShellFrameRepairResult {
    pub fn new(diagnosis: DeviceShellFrameDiagnosis, applied: bool, backup_path: Option<String>) -> TrailResult<Self> {
        if applied != backup_path.is_some() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A backup path is reported exactly when a repair was applied.",
            )
            .detail("deviceId", diagnosis.device_id.as_str()));
        }
        Ok(Self { diagnosis, applied, backup_path })
    }
}

/// Optional adapter capability: explain why a device's configuration declares no usable physical
/// shell and, with the person's explicit confirmation, rewrite it so the platform's own window has
/// one too.
///
/// Trail's mirror needs neither: it uses the hardware profile's shell on its own. Diagnosis is
/// read-only, and `repair_shell_frame` writes only when `confirmed` is true, keeping a backup of
/// what it replaces.
#[async_trait]
pub trait DeviceShellFrameRepairing: Send + Sync {
    async fn diagnose_shell_frame(&self, device_id: &DeviceId) -> TrailResult<DeviceShellFrameDiagnosis>;
    async fn repair_shell_frame(
        &self,
        device_id: &DeviceId,
        confirmed: bool,
    ) -> TrailResult<DeviceShellFrameRepairResult>;
}

/// Optional adapter capability: shell art Trail downloads on demand into its data folder (the
/// Android Emulator's hardware profiles without a local skin get Android Studio's art from AOSP).
///
/// Resolving a frame never waits on the network: it starts the download and answers without the
/// shell; the art's arrival is announced here, so a client resolves the frame again (and a fold's
/// 3D model loads) on that push instead of polling.
#[async_trait]
pub trait DeviceShellArtProviding: Send + Sync {
    /// The hardware profiles whose art is downloaded now, sorted.
    async fn downloaded_shell_art(&self) -> Vec<String>;
    /// Yields after each download that lands; the observer reads `downloaded_shell_art` again.
    fn shell_art_changes(&self) -> EventStream<()>;
}

#[cfg(test)]
mod tests {
    use super::*;
    use trail_base::DeviceNamespace;

    fn device() -> DeviceId {
        DeviceId::new(DeviceNamespace::AndroidEmulator, "Trail_Pixel_8").unwrap()
    }

    fn plan() -> DeviceShellFrameRepairPlan {
        DeviceShellFrameRepairPlan {
            config_path: "/avd/Trail_Pixel_8.avd/config.ini".into(),
            lines: vec!["skin.dynamic=yes".into(), "skin.name=pixel_8".into(), "skin.path=/sdk/skins/pixel_8".into()],
            skin_path: "/sdk/skins/pixel_8".into(),
            art_source: None,
        }
    }

    fn diagnosis(
        state: DeviceShellFrameState,
        repair: Option<DeviceShellFrameRepairPlan>,
        reason: Option<DeviceShellFrameUnrepairableReason>,
    ) -> TrailResult<DeviceShellFrameDiagnosis> {
        DeviceShellFrameDiagnosis::new(device(), state, None, None, repair, reason)
    }

    #[test]
    fn an_available_shell_carries_neither_a_repair_nor_a_reason() {
        assert!(diagnosis(DeviceShellFrameState::Available, Some(plan()), None).is_err());
        let available = diagnosis(DeviceShellFrameState::Available, None, None).unwrap();
        assert!(!available.needs_attention() && available.trail_shows_frame());
    }

    #[test]
    fn a_missing_shell_carries_exactly_one_of_a_repair_or_a_reason() {
        let state = DeviceShellFrameState::SkinNotDeclared;
        let reason = DeviceShellFrameUnrepairableReason::SkinNotOnThisMac;
        assert!(diagnosis(state, None, None).is_err());
        assert!(diagnosis(state, Some(plan()), Some(reason)).is_err());
        let repairable = diagnosis(state, Some(plan()), None).unwrap();
        assert_eq!(repairable.repair, Some(plan()));
        assert!(repairable.needs_attention() && repairable.trail_shows_frame());
        assert!(!diagnosis(state, None, Some(reason)).unwrap().trail_shows_frame());
    }

    #[test]
    fn a_backup_is_reported_exactly_when_the_repair_was_applied() {
        let diagnosis = diagnosis(DeviceShellFrameState::Available, None, None).unwrap();
        assert!(DeviceShellFrameRepairResult::new(diagnosis.clone(), true, None).is_err());
        assert!(DeviceShellFrameRepairResult::new(diagnosis.clone(), false, Some("/b".into())).is_err());
        let result = DeviceShellFrameRepairResult::new(diagnosis, true, Some("/b".into())).unwrap();
        let json = serde_json::to_string(&result).unwrap();
        assert!(json.contains(r#""deviceID":"android-emulator:Trail_Pixel_8""#), "{json}");
        assert_eq!(serde_json::from_str::<DeviceShellFrameRepairResult>(&json).unwrap(), result);
    }
}
