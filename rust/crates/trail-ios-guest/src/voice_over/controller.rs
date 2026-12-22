//! VoiceOver of one iOS Simulator Session: on/off, commands, cursor and actions through the
//! resident guest helper `trail-sim-screen-reader`; the state read before every input comes from
//! the host, without a guest round-trip. What VoiceOver SAYS (speech, app announcements) is not
//! read from the helper: it comes from the log of the `vot` process (`speech_journal`,
//! [`IosSimulatorVoiceOverLogReader`]), pushed, with the full text, like on the physical iPhone.
//!
//! Rules measured on iOS 27.2:
//! - The Session's HID connection must exist before VoiceOver starts, or VoiceOver picks an empty
//!   display and drops every touch. The caller prepares input first.
//! - The helper's server connection dies when VoiceOver restarts: after turning it on, the helper
//!   process is started again.
//! - VoiceOver takes 1–20 s to answer after turning on and sometimes turns itself back off: the
//!   wait is [`IosSimulatorVoiceOverStart`].

use std::collections::BTreeSet;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use serde_json::{Map, Value, json};
use tokio::time::Instant;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_ios_shared::{VoiceOverFrame, VoiceOverLogJournal};
use trail_ios_toolchain::{IosSimulatorConfiguration, LOG, SharedCommandExecutor};
use trail_logging::LogValue;

use super::log_reader::IosSimulatorVoiceOverLogReader;
use super::preferences::IosSimulatorAccessibilityPreferences;
use super::restore::{IosVoiceOverRestoreFiles, IosVoiceOverRestoreMoment, IosVoiceOverRestoreRecord};
use super::start::{IosSimulatorVoiceOverStart, IosSimulatorVoiceOverStartActions, IosSimulatorVoiceOverStatus};
use crate::guest_helper::{IosSimulatorGuestHelper, IosSimulatorGuestHelperRecipe};
use crate::json::boolean;
use crate::resident_guest_helper::{
    IosSimulatorResidentGuestHelper, IosSimulatorResidentGuestHelperOptions, IosSimulatorResidentLaunch,
};
use crate::resident_process::IosSimulatorResidentProcessLaunching;

/// How long the device's preference file may lag a toggle Trail made (measured 1–3 s).
const PREFERENCE_LAG: Duration = Duration::from_secs(6);
/// VoiceOver going down keeps running this long after the setting flips off.
const SHUTDOWN_SETTLE: Duration = Duration::from_secs(3);
/// How long VoiceOver's server must keep answering to count as started: a start that will not
/// hold goes off (or loses its server) within that.
const HOLD_CHECK: Duration = Duration::from_millis(1_500);
/// A press that navigates returns once the app handled it (measured up to ~3 s).
const ACTION_TIMEOUT: Duration = Duration::from_secs(15);

/// What `cursor` read: the frame is in screen points; fields the server did not report are `None`.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct IosSimulatorVoiceOverCursor {
    pub frame: Option<VoiceOverFrame>,
    pub label: Option<String>,
    pub process_id: Option<i32>,
    pub bundle_id: Option<String>,
    pub rotor: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IosSimulatorVoiceOverCursorAction {
    Press,
    LongPress,
}

impl IosSimulatorVoiceOverCursorAction {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Press => "press",
            Self::LongPress => "longPress",
        }
    }
}

#[derive(Default)]
pub struct IosSimulatorVoiceOverOptions {
    /// The resident helper's process launcher; a child process when not given.
    pub launcher: Option<Arc<dyn IosSimulatorResidentProcessLaunching>>,
    /// The host's copy of the device's preferences when not given.
    pub preferences: Option<IosSimulatorAccessibilityPreferences>,
    pub restore_files: Option<IosVoiceOverRestoreFiles>,
}

#[derive(Default)]
struct State {
    /// The state Trail confirmed last and when; the host preference lags a toggle by 1–3 s.
    confirmed: Option<(bool, SystemTime)>,
    supported_command_names: Option<BTreeSet<String>>,
    last_disabled: Option<Instant>,
}

pub struct IosSimulatorVoiceOver {
    device_udid: String,
    helper: IosSimulatorResidentGuestHelper,
    preferences: IosSimulatorAccessibilityPreferences,
    restore_files: Option<IosVoiceOverRestoreFiles>,
    device_id: DeviceId,
    state: Mutex<State>,
    /// The Session's VoiceOver speech: the log of VoiceOver's own process, read apart from the
    /// helper.
    log_reader: IosSimulatorVoiceOverLogReader,
}

impl IosSimulatorVoiceOver {
    pub const RECIPE: IosSimulatorGuestHelperRecipe = IosSimulatorGuestHelperRecipe {
        name: "trail-sim-screen-reader",
        source: Some(include_str!(
            "../../../../../Sources/Platforms/iOS/TrailIOSSimulator/Resources/trail-sim-screen-reader.m"
        )),
        // v7: `speechRate`/`setSpeechRate` (v8: by AXSettings; v9: fresh reads). v10: no speech journal, `speech`
        // and `follow` gone (speech comes from VoiceOver's log). v11: `status` says whether the helper is stale.
        // v12: `captionPanel`/`setCaptionPanel`. v13: setting-only read for touch dispatch.
        // v14: restore application accessibility independently of VoiceOver.
        version: "v14",
        frameworks: &["Foundation"],
        entitlements: &["com.apple.accessibility.api"],
        deployment_target: "17.0",
    };

    pub fn new(
        device_id: DeviceId,
        configuration: &IosSimulatorConfiguration,
        command_executor: SharedCommandExecutor,
        options: IosSimulatorVoiceOverOptions,
    ) -> Self {
        let device_udid = device_id.native_identifier().to_owned();
        let mut helper_options = IosSimulatorResidentGuestHelperOptions::new(configuration.xcrun_path.clone());
        if let Some(launcher) = options.launcher {
            helper_options.launcher = launcher;
        }
        Self {
            log_reader: IosSimulatorVoiceOverLogReader::new(device_udid.clone(), configuration.xcrun_path.clone()),
            helper: IosSimulatorResidentGuestHelper::new(
                IosSimulatorGuestHelper::new(Self::RECIPE, configuration.clone(), command_executor),
                IosSimulatorResidentLaunch {
                    device_udid: device_udid.clone(),
                    arguments: vec![Self::owner_token(&configuration.data_directory)],
                },
                helper_options,
            ),
            preferences: options.preferences.unwrap_or_else(|| IosSimulatorAccessibilityPreferences::new(&device_udid)),
            restore_files: options.restore_files,
            device_id,
            device_udid,
            state: Mutex::default(),
        }
    }

    /// The helper's owner: this daemon's data directory, so daemons of other builds never end
    /// each other's helper on the same Simulator.
    pub fn owner_token(data_directory: &Path) -> String {
        let path = trail_host::paths::standardized(data_directory);
        let hash = path.as_os_str().as_encoded_bytes().iter().fold(0xcbf2_9ce4_8422_2325_u64, |hash, byte| {
            (hash ^ u64::from(*byte)).wrapping_mul(0x0000_0100_0000_01b3)
        });
        format!("{hash:x}")
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn confirm(&self, enabled: bool) {
        self.state().confirmed = Some((enabled, SystemTime::now()));
    }

    /// Cheap read for every input: Trail's own confirmed state, unless the device's preference
    /// changed after it (someone else toggled VoiceOver), then the preference.
    pub fn observed_enabled(&self) -> bool {
        let preference = self.preferences.voice_over_enabled();
        // The guest writes the file 1–3 s after a toggle, sometimes with the old value first: only
        // a change well after Trail's own is someone else's.
        if let Some((enabled, at)) = self.state().confirmed
            && preference.modified.is_none_or(|modified| modified <= at + PREFERENCE_LAG)
        {
            return enabled;
        }
        preference.enabled.unwrap_or(false)
    }

    /// A read through the helper: the setting itself, and whether the server answers.
    pub async fn status(&self) -> TrailResult<(bool, bool)> {
        let current = self.start_status().await?;
        Ok((current.enabled, current.server))
    }

    /// Reads only the live setting, so deciding whether to dispatch a touch never waits for the
    /// VoiceOver server to answer.
    pub async fn enabled_for_touch(&self) -> TrailResult<bool> {
        let answer = self.request(json!({"op": "enabled"}), None).await?;
        answer.get("enabled").and_then(boolean).ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The VoiceOver helper did not report whether VoiceOver is on.",
            )
        })
    }

    pub async fn restore_app_access(&self) -> TrailResult<bool> {
        let answer = self.request(json!({"op": "restoreAppAccess"}), None).await?;
        Ok(answer.get("restored").and_then(boolean) == Some(true))
    }

    async fn start_status(&self) -> TrailResult<IosSimulatorVoiceOverStatus> {
        let answer = self.request(json!({"op": "status"}), None).await?;
        let flag = |key: &str| answer.get(key).and_then(boolean).unwrap_or(false);
        Ok(IosSimulatorVoiceOverStatus { enabled: flag("enabled"), server: flag("server"), stale: flag("stale") })
    }

    /// VoiceOver's speaking rate as its Settings slider holds it, 0...1 (0.5 is the default). Read
    /// with VoiceOver off too: it is a preference, not the server's.
    pub async fn speech_rate(&self) -> TrailResult<f64> {
        rate(&self.request(json!({"op": "speechRate"}), None).await?)
    }

    /// Writes VoiceOver's speaking rate (0...1) and returns it read back.
    pub async fn set_speech_rate(&self, value: f64) -> TrailResult<f64> {
        rate(&self.request(json!({"op": "setSpeechRate", "rate": value}), None).await?)
    }

    /// Whether VoiceOver's Caption Panel shows what it says on the screen. Read with VoiceOver off
    /// too: it is a preference, not the server's.
    pub async fn caption_panel(&self) -> TrailResult<bool> {
        shown(&self.request(json!({"op": "captionPanel"}), None).await?)
    }

    /// Shows or hides VoiceOver's Caption Panel and returns it read back.
    pub async fn set_caption_panel(&self, value: bool) -> TrailResult<bool> {
        shown(&self.request(json!({"op": "setCaptionPanel", "shown": value}), None).await?)
    }

    /// Turns VoiceOver on or off and returns the state read back. On: records the restore first,
    /// then waits for the server to answer, trying again when it does not.
    pub async fn set_enabled(&self, enabled: bool) -> TrailResult<bool> {
        let (was_enabled, server) = self.status().await?;
        if was_enabled == enabled && (!enabled || server) {
            self.confirm(enabled);
            return Ok(enabled);
        }
        if enabled {
            // Before the change: a daemon that dies with VoiceOver on puts it back on the next
            // acquisition. VoiceOver on before Trail stays Trail's to leave alone.
            if !was_enabled && let Some(files) = &self.restore_files {
                files
                    .save(&IosVoiceOverRestoreRecord::default(), &self.device_id)
                    .map_err(|error| record_failed(&error))?;
            }
            // VoiceOver turned on while the previous one is still going down turns itself off ~3 s
            // later (measured 27.2): wait for that shutdown first.
            let last_disabled = self.state().last_disabled;
            if let Some(last_disabled) = last_disabled {
                tokio::time::sleep_until(last_disabled + SHUTDOWN_SETTLE).await;
            }
            if !self.start().await? {
                // Never leave a half-started VoiceOver behind a reported "off"; one that was on
                // before Trail stays the user's.
                if !was_enabled {
                    self.disable_and_forget().await?;
                }
                self.confirm(false);
                return Ok(false);
            }
        } else {
            self.disable_and_forget().await?;
        }
        let (now_enabled, _) = self.status().await?;
        self.confirm(now_enabled);
        self.state().supported_command_names = None;
        Ok(now_enabled)
    }

    async fn disable(&self) -> TrailResult<()> {
        self.request(json!({"op": "disable"}), None).await?;
        self.state().last_disabled = Some(Instant::now());
        Ok(())
    }

    async fn disable_and_forget(&self) -> TrailResult<()> {
        self.disable().await?;
        match &self.restore_files {
            Some(files) => files.remove(&self.device_id).map_err(|error| record_failed(&error)),
            None => Ok(()),
        }
    }

    /// Off and on again without touching the restore record: the touch connection changed and
    /// VoiceOver keeps listening to the old one.
    pub async fn restart_for_new_touch_connection(&self) -> TrailResult<()> {
        self.request(json!({"op": "disable"}), None).await?;
        tokio::time::sleep(SHUTDOWN_SETTLE).await;
        let answered = self.start().await?;
        let (enabled, _) = self.status().await?;
        self.confirm(enabled);
        self.state().supported_command_names = None;
        if !answered {
            LOG.debug(
                "VoiceOver did not answer after restarting for touch",
                &[("device", LogValue::id(&self.device_udid))],
            );
        }
        Ok(())
    }

    /// Turns VoiceOver on and waits for a server that holds ([`IosSimulatorVoiceOverStart`]).
    async fn start(&self) -> TrailResult<bool> {
        let started = Instant::now();
        let start = IosSimulatorVoiceOverStart { hold: HOLD_CHECK, settle: SHUTDOWN_SETTLE, ..Default::default() };
        let outcome = start.run(&Device { voice_over: self, origin: started }).await?;
        let last = outcome.last;
        LOG.debug(
            "VoiceOver start",
            &[
                ("device", LogValue::id(&self.device_udid)),
                ("started", LogValue::public(outcome.started)),
                ("ms", LogValue::public(started.elapsed().as_millis())),
                ("reads", LogValue::public(outcome.reads)),
                ("reenabled", LogValue::public(outcome.reenabled)),
                ("helperRestarts", LogValue::public(outcome.helper_restarts)),
                ("enabled", LogValue::public(last.is_some_and(|status| status.enabled))),
                ("server", LogValue::public(last.is_some_and(|status| status.server))),
            ],
        );
        Ok(outcome.started)
    }

    /// The `VOSCommand` names this runtime has, among `names`; read once per VoiceOver start.
    pub async fn supported_commands(&self, names: &[String]) -> TrailResult<BTreeSet<String>> {
        if let Some(supported) = self.state().supported_command_names.clone() {
            return Ok(supported);
        }
        let answer = self.request(json!({"op": "commands", "names": names}), None).await?;
        let supported: BTreeSet<String> = answer
            .get("supported")
            .and_then(Value::as_array)
            .and_then(|values| values.iter().map(|value| value.as_str().map(str::to_owned)).collect())
            .unwrap_or_default();
        if !supported.is_empty() {
            self.state().supported_command_names = Some(supported.clone());
        }
        Ok(supported)
    }

    /// Sends a VoiceOver command by its `VOSCommand` name; returns whether VoiceOver handled it.
    pub async fn command(&self, name: &str) -> TrailResult<bool> {
        let answer = self.request(json!({"op": "command", "name": name}), None).await?;
        Ok(answer.get("handled").and_then(boolean).unwrap_or(false))
    }

    pub async fn cursor(&self) -> TrailResult<IosSimulatorVoiceOverCursor> {
        let answer = self.request(json!({"op": "cursor"}), None).await?;
        let frame = answer.get("frame").and_then(Value::as_object).and_then(|frame| {
            let number = |key: &str| frame.get(key).and_then(Value::as_f64);
            Some(VoiceOverFrame {
                x: number("x")?,
                y: number("y")?,
                width: number("width")?,
                height: number("height")?,
            })
        });
        let text = |key: &str| answer.get(key).and_then(Value::as_str).map(str::to_owned);
        Ok(IosSimulatorVoiceOverCursor {
            frame,
            label: text("label"),
            process_id: answer.get("pid").and_then(Value::as_i64).and_then(|pid| i32::try_from(pid).ok()),
            bundle_id: text("bundleID"),
            rotor: text("rotor"),
        })
    }

    /// `press` or `longPress` on the cursor's element.
    pub async fn perform(&self, action: IosSimulatorVoiceOverCursorAction) -> TrailResult<()> {
        let answer = self.request(json!({"op": action.as_str()}), Some(ACTION_TIMEOUT)).await?;
        if answer.get("performed").and_then(boolean).unwrap_or(false) {
            return Ok(());
        }
        Err(TrailError::new(
            TrailErrorCode::TargetNotActionable,
            "The element under the VoiceOver cursor did not take the action.",
        )
        .detail("action", action.as_str()))
    }

    /// The journal of what VoiceOver says (phrases, app announcements, cursor line), fed by the log
    /// of its `vot` process, the same lines and the same journal as the physical iPhone. Opens the
    /// log stream on first use (call it only with VoiceOver on) and again when its process exited.
    /// Cursor and rotor still come from the helper (`cursor`).
    pub async fn speech_journal(&self) -> TrailResult<VoiceOverLogJournal> {
        self.log_reader.start().await?;
        Ok(self.log_reader.journal().clone())
    }

    /// Ends the helper and the log stream; the Session is going away.
    pub async fn close(&self) {
        self.helper.close().await;
        self.log_reader.close().await;
    }

    /// Turns VoiceOver off when a record says Trail turned it on and `moment` covers it. Best
    /// effort: a failure is logged and the record stays for the next chance.
    pub async fn restore(&self, moment: IosVoiceOverRestoreMoment) -> bool {
        let Some(files) = &self.restore_files else { return false };
        let restored = async {
            let record = files.load(&self.device_id).map_err(|error| record_failed(&error))?;
            if !record.is_some_and(|record| moment.applies(&record)) {
                return Ok(false);
            }
            if self.status().await?.0 {
                self.disable().await?;
            }
            files.remove(&self.device_id).map_err(|error| record_failed(&error))?;
            self.confirm(false);
            Ok::<_, TrailError>(true)
        }
        .await;
        let moment = format!("{moment:?}");
        match restored {
            Ok(restored) => {
                if restored {
                    LOG.debug(
                        "VoiceOver restored off",
                        &[("device", LogValue::id(&self.device_udid)), ("moment", LogValue::private(moment))],
                    );
                }
                restored
            }
            Err(error) => {
                LOG.debug(
                    "VoiceOver restore failed",
                    &[
                        ("device", LogValue::id(&self.device_udid)),
                        ("moment", LogValue::private(moment)),
                        ("cause", LogValue::error(&error)),
                    ],
                );
                false
            }
        }
    }

    async fn request(&self, body: Value, timeout: Option<Duration>) -> TrailResult<Map<String, Value>> {
        match self.request_once(&body, timeout).await {
            Err(error)
                if error.details.iter().any(|detail| detail.key == "cause" && detail.value.starts_with("stale")) =>
            {
                // VoiceOver restarted behind this helper (elsewhere, or Trail's own off): a fresh one.
                LOG.debug(
                    "VoiceOver helper connection is stale; restarting it",
                    &[("device", LogValue::id(&self.device_udid)), ("op", LogValue::private(operation(&body)))],
                );
                self.helper.restart().await;
                self.request_once(&body, timeout).await
            }
            answer => answer,
        }
    }

    async fn request_once(&self, body: &Value, timeout: Option<Duration>) -> TrailResult<Map<String, Value>> {
        let text = self.helper.request(&body.to_string(), timeout).await?;
        let Ok(object) = serde_json::from_str::<Map<String, Value>>(&text) else {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The VoiceOver helper answered something that is not JSON.",
            )
            .detail("answer", text.chars().take(256).collect::<String>()));
        };
        if object.get("ok").and_then(boolean) == Some(true) {
            return Ok(object);
        }
        let error = object.get("error").and_then(Value::as_str).unwrap_or("unknown");
        let unavailable = is_unavailable(error);
        Err(TrailError::new(
            if unavailable { TrailErrorCode::CapabilityUnavailable } else { TrailErrorCode::HostTransportUnavailable },
            "The VoiceOver helper refused the request.",
        )
        .retryable(!unavailable)
        .detail("op", operation(body))
        .detail("cause", error.chars().take(256).collect::<String>()))
    }
}

/// The device as a start sees it.
struct Device<'a> {
    voice_over: &'a IosSimulatorVoiceOver,
    origin: Instant,
}

#[async_trait]
impl IosSimulatorVoiceOverStartActions for Device<'_> {
    async fn enable(&self) -> TrailResult<()> {
        self.voice_over.request(json!({"op": "enable"}), None).await.map(drop)
    }

    async fn restart_helper(&self) {
        self.voice_over.helper.restart().await;
    }

    async fn status(&self) -> TrailResult<IosSimulatorVoiceOverStatus> {
        self.voice_over.start_status().await
    }

    async fn sleep(&self, duration: Duration) {
        tokio::time::sleep(duration).await;
    }

    fn now(&self) -> Duration {
        self.origin.elapsed()
    }
}

fn operation(body: &Value) -> &str {
    body.get("op").and_then(Value::as_str).unwrap_or_default()
}

fn rate(answer: &Map<String, Value>) -> TrailResult<f64> {
    answer
        .get("rate")
        .and_then(Value::as_f64)
        .ok_or_else(|| TrailError::new(TrailErrorCode::Internal, "VoiceOver's speech rate answer had no rate."))
}

fn shown(answer: &Map<String, Value>) -> TrailResult<bool> {
    answer
        .get("shown")
        .and_then(boolean)
        .ok_or_else(|| TrailError::new(TrailErrorCode::Internal, "VoiceOver's caption panel answer had no value."))
}

fn is_unavailable(error: &str) -> bool {
    ["is not available", "unknown command", "cannot perform", "on no element"]
        .iter()
        .any(|reason| error.contains(reason))
}

fn record_failed(error: &std::io::Error) -> TrailError {
    TrailError::new(TrailErrorCode::Internal, "The VoiceOver restore record could not be read or written.")
        .detail("cause", error.to_string())
}
