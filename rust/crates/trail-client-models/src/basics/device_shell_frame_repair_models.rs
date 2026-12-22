//! Why a virtual device has or lacks its physical shell, and the repair of one that lacks it.

use serde::{Deserialize, Serialize};

use super::ResponseMetadata;

crate::wire_enum! {
    /// Why a device has, or lacks, its physical shell.
    DeviceShellFrameState {
        Available => "available",
        // The person turned the frame off on purpose; never advised or repaired.
        FrameDisabled => "frameDisabled",
        SkinNotDeclared => "skinNotDeclared",
        SkinPathMissing => "skinPathMissing",
        NoHardwareProfile => "noHardwareProfile",
        ConfigUnreadable => "configUnreadable",
    }
}

crate::wire_enum! {
    /// Why Trail cannot repair a device's missing shell on this Mac.
    DeviceShellFrameUnrepairableReason {
        SkinNotOnThisMac => "skinNotOnThisMac",
        NoHardwareProfile => "noHardwareProfile",
        ConfigUnreadable => "configUnreadable",
    }
}

/// What a repair writes, shown before anything is written.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceShellFrameRepairPlan {
    pub config_path: String,
    pub lines: Vec<String>,
    pub skin_path: String,
    /// Present when `skin_path` is not on this Mac yet: the pinned AOSP folder of Android Studio's
    /// art the repair downloads and copies into `skin_path` first.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub art_source: Option<String>,
}

/// One device's shell diagnosis: `repair` and `unrepairable_reason` are both absent exactly when the
/// shell is available.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DeviceShellFrameDiagnosis {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    pub state: DeviceShellFrameState,
    #[serde(rename = "hardwareModel", skip_serializing_if = "Option::is_none")]
    pub hardware_model: Option<String>,
    #[serde(rename = "declaredSkinPath", skip_serializing_if = "Option::is_none")]
    pub declared_skin_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub repair: Option<DeviceShellFrameRepairPlan>,
    #[serde(rename = "unrepairableReason", skip_serializing_if = "Option::is_none")]
    pub unrepairable_reason: Option<DeviceShellFrameUnrepairableReason>,
}

impl DeviceShellFrameDiagnosis {
    /// The frame is missing and the person did not choose that.
    pub fn needs_attention(&self) -> bool {
        self.state != DeviceShellFrameState::Available
            && self.state != DeviceShellFrameState::FrameDisabled
    }

    /// Trail shows the frame: the declared shell is there, or the hardware profile's shell is on
    /// this Mac (or downloadable: then once downloaded, never offline) and Trail uses it without
    /// writing anything. A repair then only gives the platform's own window (the Android
    /// Emulator's) its frame.
    pub fn trail_shows_frame(&self) -> bool {
        self.state == DeviceShellFrameState::Available || self.repair.is_some()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DeviceShellFrameDiagnosisReport {
    pub diagnosis: DeviceShellFrameDiagnosis,
    pub metadata: ResponseMetadata,
}

/// The outcome of a repair request: `applied` only when the configuration was rewritten, and then
/// `backup_path` names the untouched copy beside it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceShellFrameRepairReport {
    pub diagnosis: DeviceShellFrameDiagnosis,
    pub applied: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub backup_path: Option<String>,
    pub metadata: ResponseMetadata,
}
