//! What tells an observation that a device may read differently: a change made through this daemon,
//! whichever client asked, and the platform's own signal where it has one.

use std::time::Duration;

use trail_base::{
    Buffering, ChangeSignal, DeviceId, DeviceNamespace, EventStream, OnDrop, OwnedTask, TrailResult,
    ending_after_first, event_stream, merged_signals,
};
use trail_logging::LogValue;
use trail_runtime::{SessionClientKind, SessionOwnerRequest};

use super::DaemonApplication;
use crate::platform_signals::{FAILURE_RETRY, LOG, merged_with_platform_signal};

/// The client the daemon observes a device as.
pub const OBSERVER_CLIENT_INSTANCE_ID: &str = "traild-observations";

/// Changes made through this daemon, by device.
#[derive(Default)]
pub(super) struct DeviceSignals {
    pub(super) accessibility_settings: ChangeSignal<DeviceId>,
    pub(super) biometric_enrollment: ChangeSignal<DeviceId>,
    pub(super) regional: ChangeSignal<DeviceId>,
    pub(super) screen_geometry: ChangeSignal<DeviceId>,
    pub(super) screen_reader: ChangeSignal<DeviceId>,
}

/// Tells the observers of `device_id` when the caller's change ends, also when it fails: a refused
/// or half-applied change may still have moved the device, and an unchanged read is dropped.
pub(super) fn notify_when_done(signal: &ChangeSignal<DeviceId>, device_id: &DeviceId) -> OnDrop<impl FnOnce()> {
    let (signal, device_id) = (signal.clone(), device_id.clone());
    OnDrop::new(move || signal.notify(&device_id))
}

impl DaemonApplication {
    /// The platform signal `opened`, or `None` (logged) when the platform has none now: the topic's
    /// safety interval covers it.
    fn platform_signal(
        device_id: &DeviceId,
        opened: TrailResult<EventStream<()>>,
        unavailable: &'static str,
    ) -> Option<EventStream<()>> {
        opened
            .inspect_err(|error| {
                LOG.debug(
                    unavailable,
                    &[("deviceId", LogValue::id(device_id)), ("error.type", LogValue::error_type(error))],
                );
            })
            .ok()
    }

    /// The device's own settings signal: Android Emulator (the Runner's settings push) and the
    /// physical iPhone. `base` is unchanged elsewhere.
    fn with_system_settings_signal(&self, base: Vec<EventStream<()>>, device_id: &DeviceId) -> EventStream<()> {
        let own = merged_signals(base);
        if !matches!(device_id.namespace(), DeviceNamespace::AndroidEmulator | DeviceNamespace::IosDevice) {
            return own;
        }
        let (me, device) = (self.me.clone(), device_id.clone());
        merged_with_platform_signal(own, device_id, "Settings", FAILURE_RETRY, move || {
            let (me, device) = (me.clone(), device.clone());
            async move {
                let application = Self::alive(&me)?;
                let owner = SessionOwnerRequest::new(
                    SessionClientKind::Unknown,
                    OBSERVER_CLIENT_INSTANCE_ID,
                    "settings.observe-changes",
                    "observation-settings",
                    None,
                )?;
                application.require_admission()?;
                application.runtime.observe_system_settings_changes(&device, &owner).await
            }
        })
    }

    /// What tells the `accessibilitySettings` topic to read again: a change made through the daemon,
    /// and the platform's own signal when it has one (iOS Simulator: its preference files; Android
    /// Emulator: the Runner's settings push). A platform without one is read on the topic's safety
    /// interval alone.
    pub async fn observe_accessibility_setting_changes(&self, device_id: &DeviceId) -> EventStream<()> {
        let mut streams = vec![self.signals.accessibility_settings.changes(Some(device_id.clone()))];
        streams.extend(Self::platform_signal(
            device_id,
            self.runtime.accessibility_settings_changes(device_id).await,
            "Accessibility settings platform signal unavailable; daemon changes and safety interval only",
        ));
        self.with_system_settings_signal(streams, device_id)
    }

    /// A change of the screen reader made through this daemon: its switch, a command or a cursor
    /// move, whichever client asked.
    pub fn screen_reader_changes(&self, device_id: &DeviceId) -> EventStream<()> {
        self.signals.screen_reader.changes(Some(device_id.clone()))
    }

    /// The `screenReader` topic's signal: this daemon's own changes (on/off, a command, a cursor
    /// move, whichever client asked) plus the platform's (iOS Simulator: the accessibility
    /// preference files, where VoiceOver's switch lives; Android Emulator: the Runner's settings
    /// push, where TalkBack's `enabled_accessibility_services` lives). A device without one is
    /// covered by the topic's safety read.
    pub async fn observe_screen_reader_state_changes(&self, device_id: &DeviceId) -> EventStream<()> {
        let mut streams = vec![self.screen_reader_changes(device_id)];
        streams.extend(Self::platform_signal(
            device_id,
            self.runtime.accessibility_settings_changes(device_id).await,
            "Screen reader platform signal unavailable; daemon changes and safety interval only",
        ));
        self.with_system_settings_signal(streams, device_id)
    }

    /// The speech follower's signal: the platform's "the reader said something" (Runner push,
    /// VoiceOver helper event), ending with its source. Without one (the reader is off, so no helper
    /// runs) the reader's state signal stands in until its first change and then ends, so the
    /// follower opens the speech signal again right after the reader is turned on instead of after
    /// the retry backoff.
    pub async fn screen_reader_speech_signals(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.require_admission()?;
        let speech = Self::platform_signal(
            device_id,
            self.runtime.observe_screen_reader_speech_changes(device_id, owner).await,
            "Screen reader speech signal unavailable; following the reader's state until it changes",
        );
        match speech {
            Some(speech) => Ok(speech),
            None => Ok(ending_after_first(self.observe_screen_reader_state_changes(device_id).await)),
        }
    }

    /// The `regional` topic's signal: this daemon's own changes plus the platform's (the device's
    /// Settings app, a shell). The own signal is never lost: the platform source is opened, and
    /// opened again when it ends or fails, beside it; a device without one (or one the Runner cannot
    /// signal) is covered by the topic's safety read.
    pub fn observe_regional_changes(&self, device_id: &DeviceId, owner: &SessionOwnerRequest) -> EventStream<()> {
        let own = self.signals.regional.changes(Some(device_id.clone()));
        let (me, device, owner) = (self.me.clone(), device_id.clone(), owner.clone());
        merged_with_platform_signal(own, device_id, "Regional", FAILURE_RETRY, move || {
            let (me, device, owner) = (me.clone(), device.clone(), owner.clone());
            async move {
                let application = Self::alive(&me)?;
                application.require_admission()?;
                application.runtime.observe_regional_settings_changes(&device, &owner).await
            }
        })
    }

    /// The `screenGeometry` topic's signal: this daemon's own turns and folds, display settings
    /// applied through it, and the platform's geometry signal, opened under `owner`'s lease and
    /// opened again when it ends (a new Runner generation) or fails. A device without one is covered
    /// by the topic's safety read.
    ///
    /// On the Android Emulator the push cannot open while the Runner is down (a locked device):
    /// opening it again is a local check, not a device read, so it is tried every 2 s and the
    /// geometry the Runner adds (how the device is held) shows soon after the unlock.
    pub fn observe_screen_geometry_changes(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> EventStream<()> {
        let own = merged_signals(vec![
            self.signals.screen_geometry.changes(Some(device_id.clone())),
            self.signals.accessibility_settings.changes(Some(device_id.clone())),
        ]);
        let retry = if device_id.namespace() == DeviceNamespace::AndroidEmulator {
            Duration::from_secs(2)
        } else {
            FAILURE_RETRY
        };
        let (me, device, owner) = (self.me.clone(), device_id.clone(), owner.clone());
        merged_with_platform_signal(own, device_id, "ScreenGeometry", retry, move || {
            let (me, device, owner) = (me.clone(), device.clone(), owner.clone());
            async move {
                let application = Self::alive(&me)?;
                application.require_admission()?;
                application.runtime.observe_screen_geometry_changes(&device, &owner).await
            }
        })
    }

    /// "The biometric enrollment may have changed": Trail's own changes, the platform's enrollment
    /// signal where it has one, and on the Android Emulator (enrolled from Settings) the screen
    /// change signal, whose lease `owner` lives with the stream. A source that cannot open is left
    /// out (logged); the topic's safety interval covers it.
    pub async fn observe_biometric_enrollment_changes(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> EventStream<()> {
        let mut streams = vec![self.signals.biometric_enrollment.changes(Some(device_id.clone()))];
        streams.extend(Self::platform_signal(
            device_id,
            self.runtime.biometric_enrollment_changes(device_id).await,
            "Biometric enrollment platform signal unavailable",
        ));
        if device_id.namespace() == DeviceNamespace::AndroidEmulator {
            streams.extend(Self::platform_signal(
                device_id,
                self.observe_screen_content_changes(device_id, owner).await,
                "Biometric enrollment screen signal unavailable",
            ));
        }
        merged_signals(streams)
    }

    /// The platform's permission change signal for one application; the lease ends with the stream.
    pub async fn observe_permission_changes(
        &self,
        device_id: &DeviceId,
        bundle_id: &str,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.require_admission()?;
        self.runtime.observe_permission_changes(device_id, bundle_id, owner).await
    }

    /// The App Data topics' signal for one application: the files of its data folder (iOS Simulator,
    /// FSEvents) and the device's application inventory. An install, update or removal also ends the
    /// stream: the iOS container moves on a reinstall, so the observation opens the watcher again on
    /// the new one. On the Android Emulator the files are `inotifyd` run as the app; its stream ends
    /// when a source folder comes or goes, and so does this one.
    pub async fn observe_app_data_changes(
        &self,
        device_id: &DeviceId,
        application_id: &str,
        source_id: Option<&str>,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.require_admission()?;
        let mut inventory = self.runtime.observe_application_inventory_changes(device_id, owner).await?;
        let mut files = Self::platform_signal(
            device_id,
            self.runtime.observe_app_data_changes(device_id, application_id, source_id, owner).await,
            "App Data file signal unavailable; inventory and safety read only",
        );
        let (sender, merged) = event_stream(Buffering::Newest(1));
        let relayed = sender.clone();
        let relay = OwnedTask::spawn(async move {
            loop {
                let file_change = async {
                    match &mut files {
                        Some(files) => files.next().await,
                        None => std::future::pending().await,
                    }
                };
                tokio::select! {
                    changed = file_change => match changed {
                        Some(()) => {
                            relayed.send(());
                        }
                        // The file signal ended (Android: a source folder came or went, so the
                        // folders to watch changed): end the merge too, so the observation opens
                        // both again.
                        None => break,
                    },
                    changed = inventory.next() => {
                        if changed.is_some() {
                            relayed.send(());
                        }
                        break;
                    }
                }
            }
            relayed.finish();
        });
        sender.on_termination(move |_| drop(relay));
        Ok(merged)
    }

    /// The device's application inventory change signal (an install, an update, a removal); the
    /// lease ends with the stream.
    pub async fn observe_application_inventory_changes(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.require_admission()?;
        self.runtime.observe_application_inventory_changes(device_id, owner).await
    }

    /// The device's rotation lock change signal; the lease ends with the stream.
    pub async fn observe_device_rotation_lock_changes(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.require_admission()?;
        self.runtime.observe_device_rotation_lock_changes(device_id, owner).await
    }

    /// The device's fold change signal; the lease ends with the stream.
    pub async fn observe_fold_changes(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.require_admission()?;
        self.runtime.observe_fold_changes(device_id, owner).await
    }

    /// The device's screen content change signal; the lease ends with the stream.
    pub async fn observe_screen_content_changes(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.require_admission()?;
        self.runtime.observe_screen_content_changes(device_id, owner).await
    }

    /// The device's lock change signal; the lease ends with the stream.
    pub async fn observe_device_lock_changes(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<EventStream<()>> {
        self.require_admission()?;
        self.runtime.observe_device_lock_changes(device_id, owner).await
    }
}
