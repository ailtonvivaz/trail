//! What the Tools ask of the Session: the Runner's own bridges, TalkBack, and the Runner's change
//! pushes.

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_android::command::CommandRunner;
use trail_android::log::SCREEN_READER as LOG;
use trail_android::{
    AndroidRunningInstance, AndroidScreenReaderConnection, AndroidSpeechRateSetting, AndroidTalkBackCursorMove,
    AndroidTalkBackKeymap, AndroidTalkBackObservation, AndroidTalkBackRestoreFiles, AndroidTalkBackRestoreMoment,
    AndroidTalkBackSettings, AndroidTalkBackShortcut, AndroidTalkBackVariant, AndroidToolsTargetConnection,
    command_failure, restore_talkback, uhid_keyboard,
};
use trail_android_runner::{
    AndroidRunnerAccessibilityHitTest, AndroidRunnerAccessibilitySnapshot, AndroidRunnerAccessibilityToolsConnection,
    AndroidRunnerClipboardToolsConnection, AndroidRunnerPush, AndroidRunnerRegionalSupported,
    AndroidRunnerRegionalToolsConnection, AndroidRunnerScreenReaderConnection, AndroidRunnerScreenReaderEvents,
};
use trail_base::{
    CapabilityRequest, DeviceId, EventStream, OnDrop, TrailError, TrailErrorCode, TrailResult, capability_of,
};
use trail_device::{
    ApplicationInventoryChangeObserving, DeviceDisconnection, DeviceLocationChangeObserving, DeviceLockState,
    DeviceScreenReaderSpeechChangeObserving, RegionalSettingsChangeObserving, RuntimePermissionChangeObserving,
    SystemSettingsChangeObserving,
};
use trail_logging::LogValue;
use trail_runtime::{
    NormalizedPoint, PhysicalInputAction, RuntimeShutdownPreparingConnection, ScreenReaderState,
    ScreenReaderStateConnection,
};

use super::{AndroidDeviceSessionConnection, private};

impl AndroidDeviceSessionConnection {
    pub(super) fn offer_tool_capabilities(self: &Arc<Self>, request: &mut CapabilityRequest) {
        request
            .offer::<dyn AndroidToolsTargetConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerAccessibilityToolsConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerClipboardToolsConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerRegionalToolsConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerScreenReaderConnection>(|| self.clone())
            .offer::<dyn ScreenReaderStateConnection>(|| self.clone())
            .offer::<dyn AndroidScreenReaderConnection>(|| self.clone())
            .offer::<dyn RuntimeShutdownPreparingConnection>(|| self.clone())
            .offer::<dyn RuntimePermissionChangeObserving>(|| self.clone())
            .offer::<dyn ApplicationInventoryChangeObserving>(|| self.clone())
            .offer::<dyn RegionalSettingsChangeObserving>(|| self.clone())
            .offer::<dyn SystemSettingsChangeObserving>(|| self.clone())
            .offer::<dyn DeviceLocationChangeObserving>(|| self.clone())
            .offer::<dyn DeviceScreenReaderSpeechChangeObserving>(|| self.clone());
    }

    /// The ready Runner as the tool trait `T`, or the error that says why it is not there.
    pub(super) fn runner_tool<T: ?Sized + 'static>(&self, capability: &str) -> TrailResult<Arc<T>> {
        capability_of::<T, _>(&self.runner(capability)?).ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The Android Runner does not implement the requested Session tool capability.",
            )
            .detail("capability", capability)
        })
    }

    /// The ready Runner as `T`; `None` while it is not ready or does not have it.
    fn runner_tool_if_ready<T: ?Sized + 'static>(&self) -> TrailResult<Option<Arc<T>>> {
        Ok(self.runner_if_ready()?.and_then(|connection| capability_of::<T, _>(&connection)))
    }

    fn running_instance(&self) -> AndroidRunningInstance {
        AndroidRunningInstance::new(self.device_id.clone(), &self.serial, &self.boot_identity)
    }

    /// Puts back TalkBack a dead daemon left on.
    pub async fn attach_talkback_restore(&self, device_id: DeviceId, files: AndroidTalkBackRestoreFiles) {
        self.state().talkback_restore = Some((device_id.clone(), files.clone()));
        restore_talkback(self, AndroidTalkBackRestoreMoment::Acquisition, &device_id, &files).await;
    }

    /// Whether TalkBack explores by touch. A failed read counts as off, logged: input then keeps
    /// its usual path.
    pub(super) async fn screen_reader_explores_touch(&self) -> bool {
        match self.observe_talkback().await {
            Ok(observation) => observation.explores_touch,
            Err(error) => {
                LOG.debug(
                    "android_device_screen_reader_state_failed",
                    &[("serial", private(&self.serial)), ("error", LogValue::error(&error))],
                );
                false
            }
        }
    }

    pub async fn observe_talkback(&self) -> TrailResult<AndroidTalkBackObservation> {
        {
            let state = self.state();
            if let Some((observation, read_at)) = &state.talkback_observation
                && (state.talkback_settings_watch_active
                    || self.clock.now().wrapping_sub(*read_at) < Self::SCREEN_READER_STATE_LIFETIME_NANOSECONDS)
            {
                return Ok(observation.clone());
            }
        }
        let script = AndroidTalkBackObservation::shell_script();
        let result = self
            .command_runner
            .run(self.adb_shell([script.as_str()], 8 * 1_024), Duration::from_secs(3))
            .await
            .map_err(|error| command_failure(&error, "android-talkback-state"))?;
        if !result.termination.succeeded() {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Android device did not answer the screen reader read over adb.",
            )
            .retryable(true)
            .detail("operation", "android-talkback-state"));
        }
        let observation = AndroidTalkBackObservation::from_shell_output(&result.standard_output);
        self.state().talkback_observation = Some((observation.clone(), self.clock.now()));
        Ok(observation)
    }

    pub(super) fn forget_talkback_observation(&self) {
        self.state().talkback_observation = None;
    }

    async fn screen_reader_shell(&self, script: &str, operation: &'static str) -> TrailResult<String> {
        self.admitted(async {
            let result = self
                .command_runner
                .run(self.adb_shell([script], 64 * 1_024), Duration::from_secs(10))
                .await
                .map_err(|error| command_failure(&error, operation))?;
            if !result.termination.succeeded() {
                LOG.debug(
                    "android_device_screen_reader_shell_failed",
                    &[
                        ("serial", private(&self.serial)),
                        ("operation", private(operation)),
                        ("termination", private(format_args!("{:?}", result.termination))),
                    ],
                );
                return Err(TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The Android device did not answer over adb.",
                )
                .retryable(true)
                .detail("operation", operation));
            }
            Ok(result.standard_output)
        })
        .await
    }
}

#[async_trait]
impl AndroidToolsTargetConnection for AndroidDeviceSessionConnection {
    async fn android_tools_target(&self) -> TrailResult<AndroidRunningInstance> {
        let _admission = self.admit_operation()?;
        if (self.route_lost)().await {
            return Err(TrailError::device_disconnected(&self.device_id));
        }
        Ok(self.running_instance())
    }

    async fn confirm_android_tools_target(&self, expected: &AndroidRunningInstance) -> TrailResult<()> {
        if self.state().is_closing {
            return Err(Self::session_closing().detail("deviceId", self.device_id.as_str()));
        }
        if (self.route_lost)().await {
            return Err(TrailError::device_disconnected(&self.device_id));
        }
        let current = self.running_instance();
        if current != *expected {
            return Err(TrailError::new(
                TrailErrorCode::DeviceChanged,
                "The Android device instance changed during the Tool operation.",
            )
            .retryable(true)
            .detail("deviceId", self.device_id.as_str())
            .detail("expectedSerial", expected.serial.as_str())
            .detail("actualSerial", current.serial));
        }
        Ok(())
    }
}

#[async_trait]
impl AndroidRunnerAccessibilityToolsConnection for AndroidDeviceSessionConnection {
    async fn supports_accessibility_tools(&self) -> TrailResult<bool> {
        self.admitted(async {
            match self.runner_tool_if_ready::<dyn AndroidRunnerAccessibilityToolsConnection>()? {
                Some(tools) => tools.supports_accessibility_tools().await,
                None => Ok(false),
            }
        })
        .await
    }

    async fn capture_accessibility_tree(
        &self,
        maximum_node_count: i64,
        maximum_depth: i64,
    ) -> TrailResult<AndroidRunnerAccessibilitySnapshot> {
        // The admission goes with the capture, as in `capture_perception`.
        let admission = self.admit_operation()?;
        if self.lock_state() != DeviceLockState::Unlocked {
            return Err(self.locked_error("accessibility"));
        }
        let tools = self.runner_tool::<dyn AndroidRunnerAccessibilityToolsConnection>("accessibility")?;
        self.reporting_disconnection(self.synchronization_gate.with_observation(async move {
            let _admission = admission;
            tools.capture_accessibility_tree(maximum_node_count, maximum_depth).await
        }))
        .await
    }

    async fn hit_test_accessibility(
        &self,
        point: NormalizedPoint,
        maximum_node_count: i64,
        maximum_depth: i64,
    ) -> TrailResult<AndroidRunnerAccessibilityHitTest> {
        let admission = self.admit_operation()?;
        if self.lock_state() != DeviceLockState::Unlocked {
            return Err(self.locked_error("accessibility"));
        }
        let tools = self.runner_tool::<dyn AndroidRunnerAccessibilityToolsConnection>("accessibility")?;
        self.reporting_disconnection(self.synchronization_gate.with_observation(async move {
            let _admission = admission;
            tools.hit_test_accessibility(point, maximum_node_count, maximum_depth).await
        }))
        .await
    }
}

#[async_trait]
impl AndroidRunnerClipboardToolsConnection for AndroidDeviceSessionConnection {
    async fn supports_clipboard_tools(&self) -> TrailResult<bool> {
        self.admitted(async {
            match self.runner_tool_if_ready::<dyn AndroidRunnerClipboardToolsConnection>()? {
                Some(tools) => tools.supports_clipboard_tools().await,
                None => Ok(false),
            }
        })
        .await
    }

    async fn supports_clipboard_write(&self) -> TrailResult<bool> {
        self.admitted(async {
            match self.runner_tool_if_ready::<dyn AndroidRunnerClipboardToolsConnection>()? {
                Some(tools) => tools.supports_clipboard_write().await,
                None => Ok(false),
            }
        })
        .await
    }

    async fn read_clipboard(&self) -> TrailResult<String> {
        self.admitted(async {
            self.runner_tool::<dyn AndroidRunnerClipboardToolsConnection>("clipboard")?.read_clipboard().await
        })
        .await
    }

    async fn write_clipboard(&self, text: String) -> TrailResult<usize> {
        self.admitted(async {
            self.runner_tool::<dyn AndroidRunnerClipboardToolsConnection>("clipboard")?.write_clipboard(text).await
        })
        .await
    }
}

#[async_trait]
impl AndroidRunnerRegionalToolsConnection for AndroidDeviceSessionConnection {
    async fn supports_regional_tools(&self) -> TrailResult<bool> {
        self.admitted(async {
            match self.runner_tool_if_ready::<dyn AndroidRunnerRegionalToolsConnection>()? {
                Some(tools) => tools.supports_regional_tools().await,
                None => Ok(false),
            }
        })
        .await
    }

    async fn read_locales(&self) -> TrailResult<Vec<String>> {
        self.admitted(async {
            self.runner_tool::<dyn AndroidRunnerRegionalToolsConnection>("regional")?.read_locales().await
        })
        .await
    }

    async fn write_locales(&self, languages: Vec<String>) -> TrailResult<Vec<String>> {
        self.admitted(async {
            self.runner_tool::<dyn AndroidRunnerRegionalToolsConnection>("regional")?.write_locales(languages).await
        })
        .await
    }

    async fn read_supported_regional(&self) -> TrailResult<AndroidRunnerRegionalSupported> {
        self.admitted(async {
            self.runner_tool::<dyn AndroidRunnerRegionalToolsConnection>("regional")?.read_supported_regional().await
        })
        .await
    }
}

#[async_trait]
impl AndroidRunnerScreenReaderConnection for AndroidDeviceSessionConnection {
    async fn screen_reader_events(&self, since: Option<u64>) -> TrailResult<AndroidRunnerScreenReaderEvents> {
        self.admitted(async {
            self.runner_tool::<dyn AndroidRunnerScreenReaderConnection>("screenReader")?
                .screen_reader_events(since)
                .await
        })
        .await
    }

    async fn focus_screen_reader(&self, point: NormalizedPoint) -> TrailResult<bool> {
        self.admitted(async {
            self.runner_tool::<dyn AndroidRunnerScreenReaderConnection>("screenReader")?
                .focus_screen_reader(point)
                .await
        })
        .await
    }
}

#[async_trait]
impl RuntimeShutdownPreparingConnection for AndroidDeviceSessionConnection {
    async fn prepare_for_runtime_shutdown(&self) {
        let target = self.state().talkback_restore.clone();
        let Some((device_id, files)) = target else { return };
        restore_talkback(self, AndroidTalkBackRestoreMoment::RuntimeShutdown, &device_id, &files).await;
    }
}

#[async_trait]
impl ScreenReaderStateConnection for AndroidDeviceSessionConnection {
    async fn screen_reader_state(&self) -> TrailResult<Option<ScreenReaderState>> {
        Ok(self.observe_talkback().await?.state())
    }
}

#[async_trait]
impl AndroidScreenReaderConnection for AndroidDeviceSessionConnection {
    async fn talkback_observation_now(&self) -> TrailResult<AndroidTalkBackObservation> {
        self.forget_talkback_observation();
        self.observe_talkback().await
    }

    async fn talkback_observation_for_command(&self) -> TrailResult<AndroidTalkBackObservation> {
        let recent = self.observe_talkback().await?;
        if recent.enabled() { Ok(recent) } else { self.talkback_observation_now().await }
    }

    async fn talkback_settings(&self) -> TrailResult<AndroidTalkBackSettings> {
        Ok(AndroidTalkBackSettings::from_shell_output(
            &self.screen_reader_shell(AndroidTalkBackSettings::READ_SCRIPT, "android-talkback-settings").await?,
        ))
    }

    async fn prepare_talkback(&self, variant: AndroidTalkBackVariant) -> TrailResult<()> {
        self.screen_reader_shell(
            &format!("pm grant {} android.permission.POST_NOTIFICATIONS 2>/dev/null; true", variant.package_name),
            "android-talkback-grant",
        )
        .await?;
        // The reader's shortcuts type on Trail's keyboard. Plugged now, while TalkBack is still off:
        // Android announces a new keyboard ("Configure physical keyboard"), and TalkBack would read
        // that into the first command's receipt (Galaxy S20 FE, One UI 5.1). Best effort: the first
        // shortcut plugs it otherwise.
        let plugged = self
            .admitted(async { self.scrcpy_input_driver()?.plug_keyboard(&self.scrcpy_keyboards).await.map(drop) })
            .await;
        if let Err(error) = plugged {
            LOG.debug(
                "android_device_keyboard_before_talkback_failed",
                &[("serial", private(&self.serial)), ("error", LogValue::error(&error))],
            );
        }
        Ok(())
    }

    async fn apply_talkback_settings(&self, settings: &AndroidTalkBackSettings) -> TrailResult<()> {
        let _forget = OnDrop::new(|| {
            let mut state = self.state();
            state.talkback_observation = None;
            // Turning TalkBack on or off is when another build or an update shows up.
            state.talkback_versions.clear();
        });
        self.screen_reader_shell(&settings.write_script(), "android-talkback-apply").await.map(drop)
    }

    async fn talkback_version_name(&self, variant: AndroidTalkBackVariant) -> TrailResult<Option<String>> {
        let known = self.state().talkback_versions.get(variant.package_name).cloned();
        if known.is_some() {
            return Ok(known);
        }
        let output = self
            .screen_reader_shell(
                &AndroidTalkBackKeymap::version_script(variant.package_name),
                "android-talkback-version",
            )
            .await?;
        let version = AndroidTalkBackKeymap::version_name(&output);
        // An unread version is asked again next time.
        if let Some(version) = &version {
            self.state().talkback_versions.insert(variant.package_name.to_owned(), version.clone());
        }
        Ok(version)
    }

    async fn send_talkback_shortcut(&self, shortcut: AndroidTalkBackShortcut) -> TrailResult<()> {
        self.admitted(async {
            let reports = uhid_keyboard::reports(&shortcut)?;
            self.scrcpy_input_driver()?.send_talk_back_shortcut(&reports, &self.scrcpy_keyboards).await
        })
        .await
    }

    async fn speech_rate_setting(&self) -> TrailResult<i64> {
        Ok(AndroidSpeechRateSetting::rate(
            &self.screen_reader_shell(AndroidSpeechRateSetting::READ_SCRIPT, "android-speech-rate").await?,
        ))
    }

    async fn set_speech_rate_setting(&self, rate: i64) -> TrailResult<()> {
        self.screen_reader_shell(&AndroidSpeechRateSetting::write_script(rate), "android-speech-rate-set")
            .await
            .map(drop)
    }

    async fn talkback_move_cursor(&self, point: NormalizedPoint) -> TrailResult<AndroidTalkBackCursorMove> {
        // The Runner sets the accessibility focus itself: no touch for TalkBack to interpret.
        Ok(AndroidTalkBackCursorMove::AccessibilityFocus { focused: self.focus_screen_reader(point).await? })
    }

    async fn talkback_two_finger_swipe(&self, from: NormalizedPoint, to: NormalizedPoint) -> TrailResult<()> {
        self.admitted(async { self.scrcpy_input_driver()?.two_finger_swipe(from, to, 300_000_000).await }).await
    }

    async fn send_system_back(&self) -> TrailResult<()> {
        self.admitted(async {
            self.scrcpy_input_driver()?.perform(&PhysicalInputAction::Back { best_effort: false }).await
        })
        .await
    }
}

#[async_trait]
impl RuntimePermissionChangeObserving for AndroidDeviceSessionConnection {
    async fn runtime_permission_changes(&self) -> TrailResult<EventStream<()>> {
        self.runner_pushes(AndroidRunnerPush::PermissionsChanged, "permission changes").await
    }
}

#[async_trait]
impl ApplicationInventoryChangeObserving for AndroidDeviceSessionConnection {
    async fn application_inventory_changes(&self) -> TrailResult<EventStream<()>> {
        self.runner_pushes(AndroidRunnerPush::PackagesChanged, "application changes").await
    }
}

#[async_trait]
impl RegionalSettingsChangeObserving for AndroidDeviceSessionConnection {
    async fn regional_settings_changes(&self) -> TrailResult<EventStream<()>> {
        self.runner_pushes(AndroidRunnerPush::RegionalChanged, "regional changes").await
    }
}

#[async_trait]
impl SystemSettingsChangeObserving for AndroidDeviceSessionConnection {
    async fn system_settings_changes(&self) -> TrailResult<EventStream<()>> {
        self.runner_pushes(AndroidRunnerPush::SettingsChanged, "settings changes").await
    }
}

#[async_trait]
impl DeviceLocationChangeObserving for AndroidDeviceSessionConnection {
    async fn device_location_changes(&self) -> TrailResult<EventStream<()>> {
        self.runner_pushes_or_ready(AndroidRunnerPush::LocationChanged, "location changes").await
    }
}

#[async_trait]
impl DeviceScreenReaderSpeechChangeObserving for AndroidDeviceSessionConnection {
    async fn screen_reader_speech_changes(&self) -> TrailResult<EventStream<()>> {
        self.runner_pushes_or_ready(AndroidRunnerPush::ScreenReaderChanged, "screen reader speech").await
    }
}
