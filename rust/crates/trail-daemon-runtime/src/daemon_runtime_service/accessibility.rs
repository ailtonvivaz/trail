//! What assistive technology sees on a device, its settings and its screen reader.

use trail_base::{DeviceId, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{NormalizedPoint, SessionOwnerRequest};
use trail_tools::{
    AccessibilityHitTestResult, AccessibilityServiceRestartResult, AccessibilitySettingKey,
    AccessibilitySettingMutationResult, AccessibilitySettingState, AccessibilitySettingsReadMode,
    AccessibilitySettingsResult, AccessibilityTreeOptions, AccessibilityTreeResult, ApplicationAnnouncementsResult,
    ScreenReaderCommand, ScreenReaderCommandResult, ScreenReaderCursorResult, ScreenReaderCursorTarget,
    ScreenReaderSpeechMark, ScreenReaderSpeechResult, ScreenReaderStateResult,
};

use super::DaemonRuntimeService;

/// What a client asks of the screen reader's state: one change, or only the state.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct ScreenReaderStateChange {
    pub enabled: Option<bool>,
    pub speech_rate: Option<f64>,
    pub caption_panel: Option<bool>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum ScreenReaderReadResult {
    Cursor(ScreenReaderCursorResult),
    Speech(ScreenReaderSpeechResult),
    Announcements(ApplicationAnnouncementsResult),
}

impl DaemonRuntimeService {
    pub async fn capture_accessibility_tree(
        &self,
        device_id: &DeviceId,
        options: &AccessibilityTreeOptions,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AccessibilityTreeResult> {
        self.read(device_id, owner, |access| async move { self.toolbox.accessibility_tree(options, &access).await })
            .await
    }

    pub async fn accessibility_hit_test(
        &self,
        device_id: &DeviceId,
        point: NormalizedPoint,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AccessibilityHitTestResult> {
        self.read(device_id, owner, |access| async move { self.toolbox.accessibility_hit_test(point, &access).await })
            .await
    }

    pub async fn read_accessibility_settings(
        &self,
        device_id: &DeviceId,
        mode: AccessibilitySettingsReadMode,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AccessibilitySettingsResult> {
        self.read(device_id, owner, |access| async move { self.toolbox.accessibility_settings(mode, &access).await })
            .await
    }

    pub async fn apply_accessibility_setting(
        &self,
        device_id: &DeviceId,
        key: AccessibilitySettingKey,
        value: &str,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AccessibilitySettingMutationResult> {
        self.change(device_id, owner, |access| async move {
            self.toolbox.apply_accessibility_setting(key, value, &access).await
        })
        .await
    }

    pub async fn restart_accessibility_service(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AccessibilityServiceRestartResult> {
        self.change(device_id, owner, |access| async move { self.toolbox.restart_accessibility_service(&access).await })
            .await
    }

    pub async fn restore_accessibility_settings(
        &self,
        device_id: &DeviceId,
        settings: &[AccessibilitySettingState],
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AccessibilitySettingsResult> {
        self.change(device_id, owner, |access| async move {
            self.toolbox.restore_accessibility_settings(settings, &access).await
        })
        .await
    }

    /// The platform's accessibility settings change signal for the device (no Session: it watches
    /// host files). `capability_unavailable` when the platform has none.
    pub async fn accessibility_settings_changes(&self, device_id: &DeviceId) -> TrailResult<EventStream<()>> {
        self.toolbox.accessibility_settings_changes(device_id).await
    }

    pub async fn screen_reader_state(
        &self,
        device_id: &DeviceId,
        change: ScreenReaderStateChange,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ScreenReaderStateResult> {
        self.read(device_id, owner, |access| async move {
            if let Some(shown) = change.caption_panel {
                self.toolbox.set_screen_reader_caption_panel(shown, &access).await
            } else if let Some(rate) = change.speech_rate {
                self.toolbox.set_screen_reader_speech_rate(rate, &access).await
            } else if let Some(enabled) = change.enabled {
                self.toolbox.set_screen_reader_enabled(enabled, &access).await
            } else {
                self.toolbox.screen_reader_state(&access).await
            }
        })
        .await
    }

    pub async fn screen_reader_command(
        &self,
        device_id: &DeviceId,
        command: Option<ScreenReaderCommand>,
        move_to: Option<&ScreenReaderCursorTarget>,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ScreenReaderCommandResult> {
        self.change(device_id, owner, |access| async move {
            match (command, move_to) {
                (Some(command), _) => self.toolbox.perform_screen_reader_command(command, &access).await,
                (None, Some(target)) => self.toolbox.move_screen_reader_cursor(target.clone(), &access).await,
                (None, None) => Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "A screen reader command needs `command` or `moveTo`.",
                )
                .detail("field", "command")),
            }
        })
        .await
    }

    pub async fn screen_reader_read(
        &self,
        device_id: &DeviceId,
        read: &str,
        since: Option<&ScreenReaderSpeechMark>,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ScreenReaderReadResult> {
        self.read(device_id, owner, |access| async move {
            let since = since.cloned();
            Ok(match read {
                "cursor" => ScreenReaderReadResult::Cursor(self.toolbox.screen_reader_cursor(&access).await?),
                "speech" => ScreenReaderReadResult::Speech(self.toolbox.screen_reader_speech(since, &access).await?),
                _ => ScreenReaderReadResult::Announcements(
                    self.toolbox.application_announcements(since, &access).await?,
                ),
            })
        })
        .await
    }

    /// The screen reader's speech change signal (`ScreenReaderSpeechChangeObserving`); the lease ends
    /// with the stream.
    pub async fn observe_screen_reader_speech_changes(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.observe_session_signal(device_id, owner, |access| async move {
            self.toolbox.observe_screen_reader_speech_changes(&access).await
        })
        .await
    }
}
