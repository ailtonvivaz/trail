//! What the person chose for Captures, kept in `capture-settings.json`.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use serde::{Deserialize, Serialize};
use trail_base::{
    ChangeSignal, EventStream, TrailError, TrailErrorCode, TrailResult, merged_signals, run_to_completion,
};
use trail_device::{SystemAudioPermission, SystemAudioRecordingIntent};
use trail_logging::{Area, LogValue, Logger};

use crate::foundation_json::{self, Layout, Slashes};
use crate::state_errors::could_not_save;

static LOG: Logger = Logger::new(Area::Daemon, "capture-settings");

/// What the person chose for Captures, one document for the Desktop, the CLI and the MCP.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CaptureSettings {
    /// Whether a screen video records the device's sound. Off by default: turning it on is the
    /// gesture that lets Trail ask the system for permission to record system audio.
    pub records_device_sound: bool,
    /// The Desktop's "Don't ask again" of the reminder that a video is about to record without
    /// sound.
    pub sound_reminder_suppressed: bool,
}

/// The settings plus the permission the daemon last saw (derived, never persisted: the system owns
/// it).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CaptureSettingsState {
    pub settings: CaptureSettings,
    pub system_audio_permission: SystemAudioPermission,
}

/// Where the daemon keeps [`CaptureSettings`]: `capture-settings.json` in its data folder.
///
/// Same contract as `DaemonQuitSettingsStore`: the store owns the read-modify-write, each change is
/// written atomically before the cached copy advances, then `changes()` wakes the
/// `captureSettings` topic. The topic also wakes when the system audio permission outcome changes.
/// A file Trail cannot read is logged and replaced by the defaults.
///
/// Turning `records_device_sound` on from off is the gesture: it runs the intent's `grant()` (the
/// system prompt). The permission is never asked from anywhere else.
pub struct DaemonCaptureSettingsStore {
    file: PathBuf,
    system_audio: Arc<SystemAudioRecordingIntent>,
    signal: ChangeSignal<i64>,
    cached: Mutex<CaptureSettings>,
}

impl DaemonCaptureSettingsStore {
    pub fn new(data_directory: &Path, system_audio: Arc<SystemAudioRecordingIntent>) -> Self {
        let file = data_directory.join("capture-settings.json");
        // The gate opens once, when the daemon starts: a user whose setting is already on keeps it
        // open across restarts, with no probe, so no prompt without a gesture. Never lazily from a
        // read.
        let loaded = load(&file).unwrap_or_default();
        system_audio.restore(loaded.records_device_sound);
        Self {
            file,
            system_audio,
            signal: ChangeSignal::new(),
            cached: Mutex::new(loaded),
        }
    }

    fn cached(&self) -> MutexGuard<'_, CaptureSettings> {
        self.cached.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn settings(&self) -> CaptureSettings {
        *self.cached()
    }

    pub fn state(&self) -> CaptureSettingsState {
        CaptureSettingsState {
            settings: self.settings(),
            system_audio_permission: self.system_audio.permission(),
        }
    }

    /// The sound a recording gets: the per-recording override, else the setting.
    pub fn effective_sound(&self, r#override: Option<bool>) -> bool {
        r#override.unwrap_or_else(|| self.settings().records_device_sound)
    }

    /// Changes the fields given; `None` leaves a field as it is.
    pub async fn change(
        &self,
        records_device_sound: Option<bool>,
        sound_reminder_suppressed: Option<bool>,
    ) -> TrailResult<CaptureSettingsState> {
        if records_device_sound.is_none() && sound_reminder_suppressed.is_none() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A capture settings change needs recordsDeviceSound or soundReminderSuppressed.",
            ));
        }
        let (before, updated) = {
            let mut cached = self.cached();
            let before = *cached;
            let mut updated = before;
            if let Some(sound) = records_device_sound {
                updated.records_device_sound = sound;
            }
            if let Some(suppressed) = sound_reminder_suppressed {
                updated.sound_reminder_suppressed = suppressed;
            }
            if updated != before {
                self.persist(updated)?;
                *cached = updated;
            }
            (before, updated)
        };
        if updated == before {
            return Ok(self.state());
        }
        LOG.info(
            "Capture settings changed",
            &[
                ("recordsDeviceSound", LogValue::public(updated.records_device_sound)),
                ("soundReminderSuppressed", LogValue::public(updated.sound_reminder_suppressed)),
            ],
        );
        self.signal.notify_all();
        if before.records_device_sound != updated.records_device_sound {
            if updated.records_device_sound {
                // The gesture: the prompt appears now. The outcome lands in the permission state,
                // which wakes the topic again; a refusal keeps the setting on (recordings say
                // `permission_denied`).
                let system_audio = Arc::clone(&self.system_audio);
                let outcome = run_to_completion(async move { system_audio.grant().await }).await;
                let outcome = match outcome {
                    SystemAudioPermission::Granted => "granted",
                    SystemAudioPermission::Denied => "denied",
                    SystemAudioPermission::NotDetermined => "notDetermined",
                };
                LOG.info("System Audio Recording asked", &[("outcome", LogValue::public(outcome))]);
            } else {
                self.system_audio.revoke();
            }
        }
        Ok(self.state())
    }

    /// Yields after each change of the settings or of the permission outcome (latest-only per
    /// observer).
    pub fn changes(&self) -> EventStream<()> {
        merged_signals(vec![self.signal.changes(None), self.system_audio.changes()])
    }

    fn persist(&self, settings: CaptureSettings) -> TrailResult<()> {
        let failed = |cause: &dyn std::fmt::Display| could_not_save("capture settings", &self.file, cause);
        let data = foundation_json::encode(&settings, Layout::Pretty, Slashes::Escaped).map_err(|e| failed(&e))?;
        crate::atomic_file::write_creating_folder(&self.file, &data).map_err(|e| failed(&e))
    }
}

fn load(file: &Path) -> Option<CaptureSettings> {
    if !file.exists() {
        return None;
    }
    let loaded = std::fs::read(file)
        .map_err(|error| LogValue::error(&error))
        .and_then(|data| serde_json::from_slice(&data).map_err(|error| LogValue::error(&error)));
    match loaded {
        Ok(settings) => Some(settings),
        Err(reason) => {
            LOG.warning(
                "Capture settings could not be read; using the defaults",
                &[("path", LogValue::private(file.display())), ("reason", reason)],
            );
            None
        }
    }
}
