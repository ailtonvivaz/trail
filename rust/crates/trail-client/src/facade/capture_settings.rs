//! What Captures do, one document in the daemon.

use trail_api as api;
use trail_client_models::TrailCaptureSettings;

use super::send;
use crate::{TrailClient, TrailClientResult};

impl TrailClient {
    pub async fn capture_settings(&self) -> TrailClientResult<TrailCaptureSettings> {
        Ok(TrailCaptureSettings::from(&send!(self, get_capture_settings)))
    }

    pub async fn change_capture_settings(
        &self,
        records_device_sound: Option<bool>,
        sound_reminder_suppressed: Option<bool>,
    ) -> TrailClientResult<TrailCaptureSettings> {
        let request = api::CaptureSettingsChange { records_device_sound, sound_reminder_suppressed };
        Ok(TrailCaptureSettings::from(&send!(self, change_capture_settings, request)))
    }
}
