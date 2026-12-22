//! TalkBack through the Session: its state, its settings and the input a person would use.

use std::sync::Arc;

use async_trait::async_trait;
use trail_android::AndroidMicrophoneConnection;
use trail_android::{
    AndroidScreenReaderConnection, AndroidSpeechRateSetting, AndroidTalkBackCursorMove, AndroidTalkBackKeymap,
    AndroidTalkBackObservation, AndroidTalkBackRestoreMoment, AndroidTalkBackSettings, AndroidTalkBackShortcut,
    AndroidTalkBackVariant, restore_talkback, uhid_keyboard,
};
use trail_base::{CapabilityRequest, OnDrop, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{
    NormalizedPoint, PerceptionTreeElementInput, PhysicalInputAction, RuntimeShutdownPreparingConnection,
    ScreenReaderState, ScreenReaderStateConnection,
};

use super::AndroidEmulatorSessionConnection;

impl AndroidEmulatorSessionConnection {
    /// The capabilities the Session's extensions add (screen reader, microphone, element input).
    pub(super) fn offer_extension_capabilities(self: &Arc<Self>, request: &mut CapabilityRequest) {
        request
            .offer::<dyn ScreenReaderStateConnection>(|| self.clone())
            .offer::<dyn AndroidScreenReaderConnection>(|| self.clone())
            .offer::<dyn RuntimeShutdownPreparingConnection>(|| self.clone())
            .offer::<dyn AndroidMicrophoneConnection>(|| self.clone())
            .offer::<dyn PerceptionTreeElementInput>(|| self.clone());
    }

    /// Android's hid tool reads a sequence of events. EOF removes the keyboard, including when the
    /// session goes away. Only numeric data from the HID encoder enters the script.
    pub fn talkback_keyboard_script(shortcut: &AndroidTalkBackShortcut) -> TrailResult<String> {
        let descriptor = uhid_keyboard::REPORT_DESCRIPTOR.iter().map(u8::to_string).collect::<Vec<_>>().join(",");
        let mut events = vec![
            format!(
                r#"{{"id":1,"command":"register","name":"Trail keyboard","vid":0,"pid":0,"bus":"USB","descriptor":[{descriptor}]}}"#
            ),
            // Let InputReader discover the keyboard before sending the first report.
            r#"{"id":1,"command":"delay","duration":350}"#.to_owned(),
        ];
        for report in uhid_keyboard::reports(shortcut)? {
            let bytes = report.iter().map(u8::to_string).collect::<Vec<_>>().join(",");
            events.push(format!(r#"{{"id":1,"command":"report","report":[{bytes}]}}"#));
            events.push(r#"{"id":1,"command":"delay","duration":30}"#.to_owned());
        }
        let quoted: Vec<String> = events.iter().map(|event| format!("'{event}'")).collect();
        Ok(format!("printf '%s\\n' {} | hid - 2>&1", quoted.join(" ")))
    }

    pub fn hardware_keyboard_off() -> TrailError {
        TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The Android Emulator runs without a hardware keyboard (hw.keyboard=no in the AVD's configuration), so TalkBack ignores the keyboard commands Trail sends.",
        )
        .detail("reason", "emulator_hardware_keyboard_off")
        .detail("remediation", "Set hw.keyboard=yes in the AVD's config.ini, then stop and start the device.")
    }
}

#[async_trait]
impl RuntimeShutdownPreparingConnection for AndroidEmulatorSessionConnection {
    async fn prepare_for_runtime_shutdown(&self) {
        let Some((device_id, files)) = self.talkback_restore_target() else { return };
        restore_talkback(self, AndroidTalkBackRestoreMoment::RuntimeShutdown, &device_id, &files).await;
    }
}

#[async_trait]
impl ScreenReaderStateConnection for AndroidEmulatorSessionConnection {
    async fn screen_reader_state(&self) -> TrailResult<Option<ScreenReaderState>> {
        Ok(self.observe_talkback().await?.state())
    }
}

#[async_trait]
impl AndroidScreenReaderConnection for AndroidEmulatorSessionConnection {
    async fn talkback_observation_now(&self) -> TrailResult<AndroidTalkBackObservation> {
        self.forget_talkback_observation();
        self.observe_talkback().await
    }

    async fn talkback_settings(&self) -> TrailResult<AndroidTalkBackSettings> {
        let output =
            self.shell(AndroidTalkBackSettings::READ_SCRIPT_WITH_SPEECH_VOLUME, "android-talkback-settings").await?;
        Ok(AndroidTalkBackSettings::from_shell_output_with_speech_volume(&output))
    }

    async fn prepare_talkback(&self, variant: AndroidTalkBackVariant) -> TrailResult<()> {
        self.shell(
            &format!("pm grant {} android.permission.POST_NOTIFICATIONS 2>/dev/null; true", variant.package_name),
            "android-talkback-grant",
        )
        .await
        .map(|_| ())
    }

    async fn apply_talkback_settings(&self, settings: &AndroidTalkBackSettings) -> TrailResult<()> {
        let _forget = OnDrop::new(|| {
            self.forget_talkback_observation();
            // Turning TalkBack on or off is when another build or an update shows up.
            self.state().talkback_versions.clear();
        });
        self.shell(&settings.write_script(), "android-talkback-apply").await.map(|_| ())
    }

    async fn talkback_version_name(&self, variant: AndroidTalkBackVariant) -> TrailResult<Option<String>> {
        if let Some(known) = self.state().talkback_versions.get(variant.package_name) {
            return Ok(Some(known.clone()));
        }
        let output = self
            .shell(&AndroidTalkBackKeymap::version_script(variant.package_name), "android-talkback-version")
            .await?;
        let version = AndroidTalkBackKeymap::version_name(&output);
        // An unread version is asked again next time.
        match &version {
            Some(version) => self.state().talkback_versions.insert(variant.package_name.to_owned(), version.clone()),
            None => self.state().talkback_versions.remove(variant.package_name),
        };
        Ok(version)
    }

    async fn send_talkback_shortcut(&self, shortcut: AndroidTalkBackShortcut) -> TrailResult<()> {
        // TalkBack takes its commands only from a hardware keyboard: without one the chord is lost
        // in silence. Other key input (text, system keys) reaches the app either way and is not
        // checked here.
        if let Some(input) = &self.emulator_input
            && !input()?.has_hardware_keyboard()
        {
            return Err(Self::hardware_keyboard_off());
        }
        if !shortcut.modifiers.contains(&"Meta") {
            let modifiers = shortcut.modifiers.iter().map(|modifier| (*modifier).to_owned()).collect();
            let (driver, key) = (self.screen_reader_input_driver()?, shortcut.key.to_owned());
            return self.run_input_to_completion(async move { driver.chord(modifiers, key).await }).await;
        }
        // The emulator's qwerty2 layout omits Meta. Sending that chord through its keyboard can
        // deliver a bare arrow or space to the app. Never retry a failed HID report.
        let script = Self::talkback_keyboard_script(&shortcut)?;
        let output = self.shell(&script, "android-talkback-keyboard").await?;
        if !output.trim().is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::InputUnsupported,
                "The emulator could not send the TalkBack shortcut.",
            ));
        }
        Ok(())
    }

    async fn speech_rate_setting(&self) -> TrailResult<i64> {
        Ok(AndroidSpeechRateSetting::rate(
            &self.shell(AndroidSpeechRateSetting::READ_SCRIPT, "android-speech-rate").await?,
        ))
    }

    async fn set_speech_rate_setting(&self, rate: i64) -> TrailResult<()> {
        self.shell(&AndroidSpeechRateSetting::write_script(rate), "android-speech-rate-set").await.map(|_| ())
    }

    async fn talkback_move_cursor(&self, point: NormalizedPoint) -> TrailResult<AndroidTalkBackCursorMove> {
        // The Emulator's own input passes TalkBack's touch exploration: a finger is what a person
        // does.
        let driver = self.screen_reader_input_driver()?;
        self.run_input_to_completion(async move { driver.perform(PhysicalInputAction::Tap { point }).await }).await?;
        Ok(AndroidTalkBackCursorMove::Finger)
    }

    async fn talkback_two_finger_swipe(&self, from: NormalizedPoint, to: NormalizedPoint) -> TrailResult<()> {
        let driver = self.screen_reader_input_driver()?;
        self.run_input_to_completion(async move { driver.two_finger_swipe(from, to, 300_000_000).await }).await
    }

    async fn send_system_back(&self) -> TrailResult<()> {
        let driver = self.screen_reader_input_driver()?;
        self.run_input_to_completion(
            async move { driver.perform(PhysicalInputAction::Back { best_effort: false }).await },
        )
        .await
    }
}
