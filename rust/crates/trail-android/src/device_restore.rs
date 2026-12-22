//! What a physical Android device had before Trail changed it, as the restore ledger keeps it.

use serde::{Deserialize, Serialize};
use trail_device::DeviceRestoreKey;

use crate::shell_command::AndroidShell;

/// One native change that puts an Android setting back. The restore ledger stores it on disk
/// BEFORE the first change, so a daemon that dies mid-Session still undoes it later.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum AndroidSettingRestoreOperation {
    #[serde(rename = "uiModeNight")]
    UiModeNight {
        #[serde(rename = "_0")]
        mode: String,
    },
    /// `value == None` means the setting was absent: restoring deletes it.
    #[serde(rename = "setting")]
    Setting {
        namespace: String,
        name: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        value: Option<String>,
    },
    /// `None`: no override, `wm density reset`.
    #[serde(rename = "wmDensity")]
    WmDensity {
        #[serde(rename = "_0", default, skip_serializing_if = "Option::is_none")]
        density: Option<i64>,
    },
}

impl AndroidSettingRestoreOperation {
    /// One shell command (`cmd`, `settings` or `wm`) of the device.
    pub fn command(&self) -> String {
        match self {
            Self::UiModeNight { mode } => format!("cmd uimode night {mode}"),
            Self::WmDensity { density: Some(density) } => format!("wm density {density}"),
            Self::WmDensity { density: None } => "wm density reset".to_owned(),
            Self::Setting { namespace, name, value: Some(value) } => {
                format!("settings put {namespace} {name} {}", AndroidShell::quote(value))
            }
            Self::Setting { namespace, name, value: None } => format!("settings delete {namespace} {name}"),
        }
    }
}

/// What a physical Android device had for one accessibility setting before Trail changed it: the
/// value of the restore ledger entry [`android_accessibility_key`].
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AndroidAccessibilityRestore {
    /// The accessibility setting key's raw value.
    pub setting: String,
    pub operations: Vec<AndroidSettingRestoreOperation>,
}

impl AndroidAccessibilityRestore {
    pub fn new(setting: impl Into<String>, operations: Vec<AndroidSettingRestoreOperation>) -> Self {
        Self { setting: setting.into(), operations }
    }

    /// The operations as one shell line; each one must succeed for the next to run.
    pub fn command(&self) -> String {
        self.operations.iter().map(AndroidSettingRestoreOperation::command).collect::<Vec<_>>().join(" && ")
    }
}

/// The clipboard text a physical Android device had before Trail wrote to it: the value of the
/// ledger entry for the clipboard. The Runner reads the primary clip as text, so a clip that is
/// not text (an image, a URI) reads as its text form or as empty and cannot come back as it was;
/// the write confirmation says so.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AndroidClipboardRestore {
    pub text: String,
}

impl AndroidClipboardRestore {
    pub fn new(text: impl Into<String>) -> Self {
        Self { text: text.into() }
    }
}

const ACCESSIBILITY_KEY_PREFIX: &str = "android.accessibility.";

/// The ledger key of one Android accessibility setting.
pub fn android_accessibility_key(setting: &str) -> DeviceRestoreKey {
    DeviceRestoreKey(format!("{ACCESSIBILITY_KEY_PREFIX}{setting}").into())
}

/// The setting `key` undoes, `None` for any other key.
pub fn android_accessibility_setting(key: &DeviceRestoreKey) -> Option<&str> {
    key.0.strip_prefix(ACCESSIBILITY_KEY_PREFIX).filter(|setting| !setting.is_empty())
}
