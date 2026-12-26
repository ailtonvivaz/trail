//! What assistive technology sees on a device, its settings and its screen reader.

use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_runtime::{ScreenReaderReadResult, ScreenReaderStateChange};
use trail_runtime::{NormalizedPoint, SessionOwnerRequest};
use trail_tools::{
    AccessibilityHitTestResult, AccessibilityServiceRestartResult, AccessibilitySettingKey,
    AccessibilitySettingMutationResult, AccessibilitySettingState, AccessibilitySettingsReadMode,
    AccessibilitySettingsResult, AccessibilityTreeOptions, AccessibilityTreeResult, ScreenReaderCommand,
    ScreenReaderCommandResult, ScreenReaderCursorTarget, ScreenReaderSpeechMark, ScreenReaderSpeechResult,
    ScreenReaderStateResult,
};

use super::DaemonApplication;
use super::signals::notify_when_done;

impl DaemonApplication {
    pub async fn capture_accessibility_tree(
        &self,
        device_id: &DeviceId,
        options: &AccessibilityTreeOptions,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AccessibilityTreeResult> {
        self.require_admission()?;
        self.runtime.capture_accessibility_tree(device_id, options, owner).await
    }

    pub async fn accessibility_hit_test(
        &self,
        device_id: &DeviceId,
        point: NormalizedPoint,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AccessibilityHitTestResult> {
        self.require_admission()?;
        self.runtime.accessibility_hit_test(device_id, point, owner).await
    }

    pub async fn read_accessibility_settings(
        &self,
        device_id: &DeviceId,
        mode: AccessibilitySettingsReadMode,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AccessibilitySettingsResult> {
        self.require_admission()?;
        self.runtime.read_accessibility_settings(device_id, mode, owner).await
    }

    pub async fn apply_accessibility_setting(
        &self,
        device_id: &DeviceId,
        key: AccessibilitySettingKey,
        value: &str,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AccessibilitySettingMutationResult> {
        self.require_admission()?;
        let _changed = notify_when_done(&self.signals.accessibility_settings, device_id);
        self.runtime.apply_accessibility_setting(device_id, key, value, owner).await
    }

    pub async fn restart_accessibility_service(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AccessibilityServiceRestartResult> {
        self.require_admission()?;
        self.runtime.restart_accessibility_service(device_id, owner).await
    }

    pub async fn restore_accessibility_settings(
        &self,
        device_id: &DeviceId,
        settings: &[AccessibilitySettingState],
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AccessibilitySettingsResult> {
        self.require_admission()?;
        let _changed = notify_when_done(&self.signals.accessibility_settings, device_id);
        self.runtime.restore_accessibility_settings(device_id, settings, owner).await
    }

    pub async fn screen_reader_state(
        &self,
        device_id: &DeviceId,
        change: ScreenReaderStateChange,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ScreenReaderStateResult> {
        self.require_admission()?;
        let changes = [change.enabled.is_some(), change.speech_rate.is_some(), change.caption_panel.is_some()];
        let changes = changes.into_iter().filter(|changes| *changes).count();
        if changes > 1 {
            let field = if change.caption_panel.is_some() { "captionPanel" } else { "speechRate" };
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Turn the screen reader on or off, set its speech rate or its caption panel: one change per request.",
            )
            .detail("field", field));
        }
        let _changed = (changes > 0).then(|| notify_when_done(&self.signals.screen_reader, device_id));
        self.runtime.screen_reader_state(device_id, change, owner).await
    }

    pub async fn screen_reader_command(
        &self,
        device_id: &DeviceId,
        command: Option<ScreenReaderCommand>,
        move_to: Option<&ScreenReaderCursorTarget>,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ScreenReaderCommandResult> {
        self.require_admission()?;
        // A failed command may still have moved the cursor.
        let _changed = notify_when_done(&self.signals.screen_reader, device_id);
        self.runtime.screen_reader_command(device_id, command, move_to, owner).await
    }

    pub async fn screen_reader_read(
        &self,
        device_id: &DeviceId,
        read: &str,
        since: Option<&ScreenReaderSpeechMark>,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ScreenReaderReadResult> {
        self.require_admission()?;
        self.runtime.screen_reader_read(device_id, read, since, owner).await
    }

    /// The reader's speech after `since`, as the `speech` read gives it.
    pub async fn screen_reader_speech(
        &self,
        device_id: &DeviceId,
        since: Option<&ScreenReaderSpeechMark>,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ScreenReaderSpeechResult> {
        match self.screen_reader_read(device_id, "speech", since, owner).await? {
            ScreenReaderReadResult::Speech(speech) => Ok(speech),
            _ => Err(TrailError::new(TrailErrorCode::Internal, "A speech read answered another read.")),
        }
    }
}
