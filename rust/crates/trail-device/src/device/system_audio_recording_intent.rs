//! Whether the user asked for the device's sound.

use std::sync::{Arc, Mutex};

use serde::{Deserialize, Serialize};
use trail_base::{ChangeSignal, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Runtime, "system-audio");

string_enum! {
    /// What the system says about "System Audio Recording" for Trail's process (the responsible
    /// app).
    pub enum SystemAudioPermission {
        Granted = "granted",
        Denied = "denied",
        NotDetermined = "notDetermined",
    }
}

/// Runs an empty tap to trigger the system prompt and reports what the system has on record. It
/// blocks on the prompt's answer. The platform provider that owns the audio API supplies it.
pub type SystemAudioProbe = Arc<dyn Fn() -> SystemAudioPermission + Send + Sync>;

/// Whether the user asked for the device's sound, the only thing that lets Trail create a system
/// process tap (which makes the system ask for System Audio Recording). The single gate every
/// tap-creating code path asks first (a system permission is never asked by Trail on its own).
///
/// Only the gesture "turn the device-sound setting on" runs `grant()`: it runs an empty private tap
/// for a moment so the prompt appears right then, and reads the outcome. Opening the app, starting
/// the daemon or recording with the setting off never create a tap. At startup `restore` only
/// re-opens the gate for a user whose setting is already on; it does not probe, so no prompt can
/// appear without a gesture.
pub struct SystemAudioRecordingIntent {
    state: Mutex<State>,
    signal: ChangeSignal<()>,
    probe: SystemAudioProbe,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
struct State {
    is_allowed: bool,
    permission: SystemAudioPermission,
}

impl SystemAudioRecordingIntent {
    pub fn new(probe: SystemAudioProbe) -> Self {
        Self::with_state(false, SystemAudioPermission::NotDetermined, probe)
    }

    pub fn with_state(
        is_allowed: bool,
        permission: SystemAudioPermission,
        probe: SystemAudioProbe,
    ) -> Self {
        Self {
            state: Mutex::new(State {
                is_allowed,
                permission,
            }),
            signal: ChangeSignal::new(),
            probe,
        }
    }

    /// True once a gesture turned the setting on (or `restore` re-opened it): tap-creating code may
    /// run.
    pub fn is_allowed(&self) -> bool {
        crate::locked(&self.state).is_allowed
    }

    /// The last outcome: from the gesture's probe, or reported by a recording that used a tap.
    pub fn permission(&self) -> SystemAudioPermission {
        crate::locked(&self.state).permission
    }

    /// The check tap-creating code must pass before it creates a tap.
    pub fn assert_allowed(&self) -> TrailResult<()> {
        if self.is_allowed() {
            Ok(())
        } else {
            Err(sound_not_requested())
        }
    }

    /// The user's gesture: opens the gate and runs an empty tap to trigger the system prompt now.
    /// Returns the outcome (also kept in `permission`).
    pub async fn grant(&self) -> SystemAudioPermission {
        self.set_allowed(true);
        // The probe blocks on the prompt's answer; keep it off the async workers.
        let probe = self.probe.clone();
        match tokio::task::spawn_blocking(move || probe()).await {
            Ok(outcome) => {
                self.report(outcome);
                outcome
            }
            Err(error) => {
                // The probe did not answer: nothing new is known about the permission.
                LOG.debug(
                    "system_audio_probe_failed",
                    &[("error", LogValue::error(&error))],
                );
                self.permission()
            }
        }
    }

    /// The setting was turned off: no tap until the next gesture. The last outcome stays (the system
    /// keeps it).
    pub fn revoke(&self) {
        self.set_allowed(false);
    }

    /// The persisted setting at startup. Not a gesture and not a probe: it only re-opens the gate
    /// for a user whose setting is already on.
    pub fn restore(&self, is_allowed: bool) {
        if is_allowed {
            self.set_allowed(true);
        }
    }

    /// A recording that used a tap tells what it proved about the permission.
    pub fn report(&self, outcome: SystemAudioPermission) {
        {
            let mut state = crate::locked(&self.state);
            if state.permission == outcome {
                return;
            }
            state.permission = outcome;
        }
        self.signal.notify_all();
    }

    /// Yields after each change of the gate or the outcome (latest-only), for the settings topic.
    pub fn changes(&self) -> EventStream<()> {
        self.signal.changes(None)
    }

    fn set_allowed(&self, value: bool) {
        {
            let mut state = crate::locked(&self.state);
            if state.is_allowed == value {
                return;
            }
            state.is_allowed = value;
        }
        self.signal.notify_all();
    }
}

fn sound_not_requested() -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "Recording the device's sound is off. Turn it on first.",
    )
    .detail("reason", "sound_not_requested")
}

/// What providers that create taps ask. The daemon binds its intent once at startup; nothing bound
/// means not allowed, so a process that never bound it (the CLI, tests) never creates a tap.
pub struct SystemAudioRecordingEnvironment;

static BOUND: Mutex<Option<Arc<SystemAudioRecordingIntent>>> = Mutex::new(None);

impl SystemAudioRecordingEnvironment {
    pub fn bind(system_audio: Arc<SystemAudioRecordingIntent>) {
        *crate::locked(&BOUND) = Some(system_audio);
    }

    pub fn current() -> Option<Arc<SystemAudioRecordingIntent>> {
        crate::locked(&BOUND).clone()
    }

    pub fn assert_allowed() -> TrailResult<()> {
        Self::current()
            .ok_or_else(sound_not_requested)?
            .assert_allowed()
    }
}
