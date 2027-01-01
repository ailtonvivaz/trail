//! Capture settings: what Captures do (the device's sound in a video), one document in the daemon
//! read and changed the same way by every client; changes arrive on the `captureSettings` topic.

use serde::{Deserialize, Serialize};
use trail_api as api;

crate::wire_enum! {
    /// The macOS System Audio Recording permission as the daemon last saw it.
    TrailSystemAudioPermission {
        Granted => "granted",
        Denied => "denied",
        NotDetermined => "notDetermined",
    }
}

/// Platform versions named by texts about a video's sound, shown by interpolation; this is the one
/// place the numbers live. An Android device records sound from the major version of its release.
/// The iOS version explains `ios_26_or_earlier` on videos saved with that reason: iPhone and iPad
/// below it record sound over USB.
pub struct TrailDeviceSoundRequirement;

impl TrailDeviceSoundRequirement {
    pub const MINIMUM_IOS_MAJOR_VERSION: u32 = 27;
    pub const MINIMUM_ANDROID_MAJOR_VERSION: u32 = 13;
}

/// What Captures do. The default is the daemon's, also what a client assumes before its first
/// reading.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailCaptureSettings {
    /// True: a screen video records the device's sound next to the picture.
    pub records_device_sound: bool,
    /// True once the person chose "Don't ask again" on the Desktop's reminder about a video
    /// without sound.
    pub sound_reminder_suppressed: bool,
    /// Derived by the daemon, never set by a client.
    pub system_audio_permission: TrailSystemAudioPermission,
}

impl Default for TrailCaptureSettings {
    fn default() -> Self {
        Self {
            records_device_sound: false,
            sound_reminder_suppressed: false,
            system_audio_permission: TrailSystemAudioPermission::NotDetermined,
        }
    }
}

impl From<api::SystemAudioPermission> for TrailSystemAudioPermission {
    fn from(source: api::SystemAudioPermission) -> Self {
        match source {
            api::SystemAudioPermission::Granted => Self::Granted,
            api::SystemAudioPermission::Denied => Self::Denied,
            api::SystemAudioPermission::NotDetermined => Self::NotDetermined,
        }
    }
}

impl From<&api::CaptureSettings> for TrailCaptureSettings {
    fn from(source: &api::CaptureSettings) -> Self {
        Self {
            records_device_sound: source.records_device_sound,
            sound_reminder_suppressed: source.sound_reminder_suppressed,
            system_audio_permission: source.system_audio_permission.into(),
        }
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    #[test]
    fn the_daemons_document_maps_to_the_settings_and_keeps_its_keys() {
        let document = json!({
            "recordsDeviceSound": true, "soundReminderSuppressed": false,
            "systemAudioPermission": "denied",
            "metadata": {"protocolVersion": {"major": 0, "minor": 1}, "correlationId": "c"},
        });
        let wire: api::CaptureSettings = serde_json::from_value(document).expect("settings");
        assert_eq!(
            serde_json::to_value(TrailCaptureSettings::from(&wire)).expect("json"),
            json!({
                "recordsDeviceSound": true, "soundReminderSuppressed": false,
                "systemAudioPermission": "denied",
            })
        );
        assert_eq!(TrailCaptureSettings::default().system_audio_permission, TrailSystemAudioPermission::NotDetermined);
    }
}
