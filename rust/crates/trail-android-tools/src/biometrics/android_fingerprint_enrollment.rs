//! Enrolls and removes the Emulator's fingerprint the only way Android allows: enrolling drives
//! Settings' own screens (screen lock, intro, sensor touches), and removing clears the screen
//! lock, which deletes every enrolled fingerprint, then sets the same PIN back.
//!
//! Measured on API 36 (Google APIs): `FINGERPRINT_ENROLL` asks for the PIN, shows the "Set up
//! Pixel Imprint" intro (MORE until I AGREE), then "Touch the sensor"; two touches of a finger
//! that is not enrolled yet finish it. A finger already enrolled ends in "Can't complete
//! fingerprint setup". The screens are FLAG_SECURE, but the Runner reads them through
//! accessibility, so they are driven through the Session like any other input.

use std::sync::Arc;
use std::time::Duration;

use tokio::time::Instant;
use trail_android::AndroidShell;
use trail_android_runner::AndroidRunnerAccessibilityToolsConnection;
use trail_base::{OnDrop, TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::ScreenRect;
use trail_tools::{ToolSessionContext, accessibility_limits};

use super::AndroidFingerprintDump;
use crate::emulator::AndroidEmulatorToolsProvider;

static LOG: Logger = Logger::new(Area::Android, "environment");

const OPERATION: &str = "set-enrollment";
const SETTINGS_PACKAGE: &str = "com.android.settings";

/// How long Settings may take to reach each step. On a computer without a GPU it needs more than
/// 10 s to draw its first screen, and right after the first unlock the Runner takes longer still.
const STEP_LIMIT: Duration = Duration::from_secs(45);

/// In the name of the screen on which Settings asks for the PIN again.
const CONFIRM_LOCK: &str = "ConfirmLock";

/// What asks for the PIN on the way to the sensor.
#[derive(Clone, Copy, PartialEq)]
enum PinScreen {
    Keyguard,
    Settings,
}

impl PinScreen {
    fn step(self) -> &'static str {
        match self {
            Self::Keyguard => "unlock",
            Self::Settings => "screen-lock",
        }
    }
}

impl AndroidEmulatorToolsProvider {
    /// The PIN Trail creates when the device has no screen lock (fingerprints need one). A lock
    /// that verifies as this PIN is used as is; a lock with any other credential stops enrollment
    /// (Trail does not know it and never replaces it).
    pub(crate) const ENROLLMENT_PIN: &'static str = "1111";

    pub(super) async fn enroll_fingerprint(&self, context: &ToolSessionContext) -> TrailResult<bool> {
        if self.fingerprint_enrollment_count(context).await? > 0 {
            return Ok(true);
        }
        let serial = self.require_instance(context).await?.serial;
        let pin = self.enrollment_pin(&serial, context).await?;
        // Over the keyguard the Settings screens stay behind it (and the Runner cannot read them).
        self.unlock(pin, &serial, context).await?;
        // A fresh task every time: the task an earlier enrollment left behind (Home was pressed on
        // its last screen) would only be brought to the front, empty, and no screen would open
        // ("Activity not started, its current task has been brought to the front").
        self.shell(&serial, "am start --activity-clear-task -a android.settings.FINGERPRINT_ENROLL", context).await?;

        self.wait_for_activity(&serial, CONFIRM_LOCK, context).await?;
        self.enter_pin(pin, PinScreen::Settings, &serial, context).await?;

        // However the flow ends, the Settings task goes away and the task below it (the app the
        // user had open) comes back to the front as it was, not the launcher.
        let abandoned = OnDrop::new({
            let (tools, serial, context) = (self.clone(), serial.clone(), context.clone());
            move || match tokio::runtime::Handle::try_current() {
                Ok(runtime) => {
                    runtime.spawn(async move { tools.close_enrollment_task(&serial, &context).await });
                }
                Err(error) => {
                    LOG.debug("android_fingerprint_enroll_task_close_skipped", &[("error", LogValue::private(&error))]);
                }
            }
        });
        let walked = match self.accept_enrollment_intro(&serial, context).await {
            Ok(()) => self.touch_sensor_until_enrolled(&serial, context).await,
            Err(error) => Err(error),
        };
        abandoned.disarm();
        self.close_enrollment_task(&serial, context).await;
        walked?;
        Ok(self.fingerprint_enrollment_count(context).await? > 0)
    }

    pub(super) async fn remove_fingerprints(&self, context: &ToolSessionContext) -> TrailResult<bool> {
        if self.fingerprint_enrollment_count(context).await? == 0 {
            return Ok(false);
        }
        let serial = self.require_instance(context).await?.serial;
        if !self.lock_credential_is(Some(Self::ENROLLMENT_PIN), &serial, context).await? {
            return Err(unknown_lock_credential(context));
        }
        // Removing the credential deletes every fingerprint; the same PIN goes back right after.
        let secret = AndroidShell::quote_unless_plain(Self::ENROLLMENT_PIN);
        self.shell(&serial, &format!("locksettings clear --old {secret}"), context).await?;
        self.shell(&serial, &format!("locksettings set-pin {secret}"), context).await?;
        Ok(self.fingerprint_enrollment_count(context).await? > 0)
    }

    /// The intro's primary button among the Runner's nodes (role, enabled, frame). The Runner
    /// names a node's role after its Android class (`android.widget.Button` is `Button`), Compose
    /// buttons included.
    pub(crate) fn enrollment_primary_button_frame<'a>(
        nodes: impl IntoIterator<Item = (Option<&'a str>, Option<bool>, Option<ScreenRect>)>,
    ) -> Option<ScreenRect> {
        let buttons: Vec<ScreenRect> = nodes
            .into_iter()
            .filter(|(role, enabled, _)| *role == Some("Button") && *enabled != Some(false))
            .filter_map(|(_, _, frame)| frame)
            .collect();
        Self::enrollment_primary_button_among(&buttons)
    }

    /// Among the enabled buttons' frames, the right-most one on the lowest row.
    pub(crate) fn enrollment_primary_button_among(buttons: &[ScreenRect]) -> Option<ScreenRect> {
        let lowest = buttons.iter().map(|button| button.y).reduce(f64::max)?;
        // One row: buttons whose top sits within a few points of the lowest one.
        buttons
            .iter()
            .filter(|button| (button.y - lowest).abs() < 8.0)
            .max_by(|left, right| left.x.total_cmp(&right.x))
            .copied()
    }

    /// The root task holding Settings' fingerprint enrollment, from `am stack list` (each
    /// `RootTask id=` line followed by its tasks).
    pub(crate) fn enrollment_root_task_id(output: &str) -> Option<i64> {
        let mut root_task = None;
        for line in output.lines() {
            let text = line.trim();
            if let Some(rest) = text.strip_prefix("RootTask id=") {
                root_task = rest.split(|c: char| !c.is_ascii_digit()).next().and_then(|id| id.parse().ok());
            } else if text.starts_with("taskId=")
                && text.contains(&format!("{SETTINGS_PACKAGE}/"))
                && text.to_lowercase().contains("fingerprint")
            {
                return root_task;
            }
        }
        None
    }

    /// Removes the enrollment's Settings task so the task under it comes back as it was. Best
    /// effort: a task that is already gone, or a removal that fails, leaves the screen to the user.
    async fn close_enrollment_task(&self, serial: &str, context: &ToolSessionContext) {
        let closed = async {
            let list = self.shell(serial, "am stack list", context).await?;
            let Some(root_task) = Self::enrollment_root_task_id(&list) else {
                LOG.debug(
                    "android_fingerprint_enroll_task_absent",
                    &[("device", LogValue::public(context.device_id().clone()))],
                );
                return Ok(());
            };
            self.shell(serial, &format!("cmd activity stack remove {root_task}"), context).await?;
            Ok::<_, TrailError>(())
        };
        if let Err(error) = closed.await {
            LOG.debug(
                "android_fingerprint_enroll_task_close_failed",
                &[("device", LogValue::public(context.device_id().clone())), ("error", LogValue::error(&error))],
            );
        }
    }

    /// A fingerprint needs a secure screen lock. With none, Trail sets its PIN; with Trail's PIN
    /// it goes on; any other credential stops here. Returns the PIN enrollment confirms with.
    async fn enrollment_pin(&self, serial: &str, context: &ToolSessionContext) -> TrailResult<&'static str> {
        if self.lock_credential_is(None, serial, context).await? {
            self.shell(serial, &format!("locksettings set-pin {}", Self::ENROLLMENT_PIN), context).await?;
            LOG.debug(
                "android_fingerprint_enroll_set_pin",
                &[("device", LogValue::public(context.device_id().clone()))],
            );
            return Ok(Self::ENROLLMENT_PIN);
        }
        if !self.lock_credential_is(Some(Self::ENROLLMENT_PIN), serial, context).await? {
            return Err(unknown_lock_credential(context));
        }
        Ok(Self::ENROLLMENT_PIN)
    }

    async fn unlock(&self, pin: &str, serial: &str, context: &ToolSessionContext) -> TrailResult<()> {
        self.shell(serial, "input keyevent KEYCODE_WAKEUP", context).await?;
        self.enter_pin(pin, PinScreen::Keyguard, serial, context).await
    }

    /// Types `pin`, already verified, into `screen` until it goes away. Right after a slow computer
    /// starts the device, a screen is in front before it listens and loses what is typed. Android
    /// does not lock out a PIN that arrives in part a time or two.
    async fn enter_pin(
        &self,
        pin: &str,
        screen: PinScreen,
        serial: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<()> {
        let deadline = Instant::now() + STEP_LIMIT;
        while self.asks_for_pin(screen, serial, context).await? {
            if Instant::now() >= deadline {
                return Err(enrollment_stuck(screen.step(), context));
            }
            if screen == PinScreen::Keyguard {
                self.shell(serial, "wm dismiss-keyguard", context).await?;
                tokio::time::sleep(Duration::from_secs(1)).await;
                // It may have just gone: the PIN is never typed into what was behind it.
                if !self.asks_for_pin(screen, serial, context).await? {
                    return Ok(());
                }
            }
            self.shell(serial, &Self::input_text(pin), context).await?;
            self.shell(serial, "input keyevent KEYCODE_ENTER", context).await?;
            for _ in 0..20 {
                tokio::time::sleep(Duration::from_millis(250)).await;
                if !self.asks_for_pin(screen, serial, context).await? {
                    return Ok(());
                }
            }
        }
        Ok(())
    }

    async fn asks_for_pin(&self, screen: PinScreen, serial: &str, context: &ToolSessionContext) -> TrailResult<bool> {
        match screen {
            PinScreen::Keyguard => self.keyguard_showing(serial, context).await,
            PinScreen::Settings => Ok(self.top_activity(serial, context).await?.contains(CONFIRM_LOCK)),
        }
    }

    /// `input text` for any credential: shell-quoted, spaces as `%s` (how `input` reads them).
    fn input_text(secret: &str) -> String {
        format!("input text {}", AndroidShell::quote_unless_plain(&secret.replace(' ', "%s")))
    }

    async fn keyguard_showing(&self, serial: &str, context: &ToolSessionContext) -> TrailResult<bool> {
        let output =
            self.shell(serial, "dumpsys activity activities | grep -m1 isKeyguardShowing; true", context).await?;
        Ok(output.contains("isKeyguardShowing=true"))
    }

    /// Whether the screen lock credential is `secret` (`None`: no secure lock at all).
    async fn lock_credential_is(
        &self,
        secret: Option<&str>,
        serial: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<bool> {
        let command = secret.map_or_else(
            || "locksettings verify".to_owned(),
            |secret| format!("locksettings verify --old {}", AndroidShell::quote_unless_plain(secret)),
        );
        let output = self.shell(serial, &format!("{command} 2>&1; true"), context).await?;
        Ok(output.contains("verified successfully"))
    }

    /// Taps the intro's primary footer button (MORE, then I AGREE) until Settings reaches the
    /// sensor screen. The intro is Compose without resource ids, and its labels follow the device
    /// language, so the button is found by place, not text: the footer's right-most button is the
    /// primary one, "No thanks" sits on its left (measured on API 36). The tree comes straight from
    /// the Runner's accessibility (the screens are FLAG_SECURE, so no screenshot), and the tap is
    /// `input tap` at the button's centre: the Session's foreground tracking may still be on the
    /// keyguard Trail just dismissed.
    async fn accept_enrollment_intro(&self, serial: &str, context: &ToolSessionContext) -> TrailResult<()> {
        let deadline = Instant::now() + STEP_LIMIT;
        while Instant::now() < deadline {
            let top = self.top_activity(serial, context).await?;
            if top.contains("FindSensor") || top.contains("EnrollEnrolling") {
                return Ok(());
            }
            if top.contains("FingerprintEnroll") {
                let tree = context
                    .access
                    .with_platform_connection(
                        |connection: Arc<dyn AndroidRunnerAccessibilityToolsConnection>| async move {
                            connection
                                .capture_accessibility_tree(
                                    accessibility_limits::MAXIMUM_NODE_COUNT as i64,
                                    accessibility_limits::MAXIMUM_DEPTH as i64,
                                )
                                .await
                        },
                    )
                    .await;
                let tree = match tree {
                    Ok(tree) => tree,
                    // The device was just unlocked: its Runner is still on the way.
                    Err(error) if error.code == TrailErrorCode::DeviceNotReady => {
                        LOG.debug("android_fingerprint_enroll_intro_unread", &[("error", LogValue::error(&error))]);
                        tokio::time::sleep(Duration::from_millis(700)).await;
                        continue;
                    }
                    Err(error) => return Err(error),
                };
                let frame = Self::enrollment_primary_button_frame(
                    tree.nodes.iter().map(|node| (node.role.as_deref(), node.enabled, node.frame_in_screen_points)),
                );
                if let Some(frame) = frame {
                    let scale = tree.geometry.scale;
                    let x = ((frame.x + frame.width / 2.0) * scale).round() as i64;
                    let y = ((frame.y + frame.height / 2.0) * scale).round() as i64;
                    self.shell(serial, &format!("input tap {x} {y}"), context).await?;
                } else {
                    LOG.debug(
                        "android_fingerprint_enroll_intro_button_absent",
                        &[("nodes", LogValue::public(tree.nodes.len()))],
                    );
                }
            }
            tokio::time::sleep(Duration::from_millis(700)).await;
        }
        Err(enrollment_stuck("intro", context))
    }

    /// Touches and lifts the matching finger until Settings finishes or the count goes up.
    async fn touch_sensor_until_enrolled(&self, serial: &str, context: &ToolSessionContext) -> TrailResult<()> {
        let finger = Self::MATCHING_FINGER_ID.to_string();
        for _ in 0..30 {
            for action in ["touch", "remove"] {
                let arguments = ["-s", serial, "emu", "finger", action, &finger].map(str::to_owned).to_vec();
                self.run_environment_adb(arguments, OPERATION, context, 64 * 1024, true).await?;
                tokio::time::sleep(Duration::from_millis(500)).await;
            }
            if self.fingerprint_enrollment_count(context).await? > 0 {
                return Ok(());
            }
            let top = self.top_activity(serial, context).await?;
            if top.contains("EnrollFinish") {
                return Ok(());
            }
            if !top.contains("FindSensor") && !top.contains("EnrollEnrolling") {
                return Err(enrollment_stuck("sensor", context));
            }
        }
        Err(enrollment_stuck("sensor", context))
    }

    async fn wait_for_activity(&self, serial: &str, name: &str, context: &ToolSessionContext) -> TrailResult<()> {
        let deadline = Instant::now() + STEP_LIMIT;
        while Instant::now() < deadline {
            if self.top_activity(serial, context).await?.contains(name) {
                return Ok(());
            }
            tokio::time::sleep(Duration::from_millis(250)).await;
        }
        Err(enrollment_stuck("screen-lock", context))
    }

    async fn top_activity(&self, serial: &str, context: &ToolSessionContext) -> TrailResult<String> {
        let output = self
            .shell(
                serial,
                "dumpsys activity activities | grep -m1 -E \"topResumedActivity|ResumedActivity:\"; true",
                context,
            )
            .await?;
        Ok(output.trim().to_owned())
    }

    async fn fingerprint_enrollment_count(&self, context: &ToolSessionContext) -> TrailResult<i64> {
        let serial = self.require_instance(context).await?.serial;
        // One argument per word, the same command the prompt and enrollment reads run.
        let arguments = ["-s", &serial, "shell", "dumpsys", "fingerprint"].map(str::to_owned).to_vec();
        let result = self.run_environment_adb(arguments, OPERATION, context, 1024 * 1024, true).await?;
        Ok(AndroidFingerprintDump::parse(&result.standard_output)?.enrolled_count)
    }

    /// One command of the device shell; its standard output.
    async fn shell(&self, serial: &str, command: &str, context: &ToolSessionContext) -> TrailResult<String> {
        let arguments = ["-s", serial, "shell", command].map(str::to_owned).to_vec();
        let result = self.run_environment_adb(arguments, OPERATION, context, 1024 * 1024, true).await?;
        Ok(result.standard_output)
    }
}

fn unknown_lock_credential(context: &ToolSessionContext) -> TrailError {
    TrailError::new(
        TrailErrorCode::TargetNotActionable,
        "The emulator's screen lock uses a credential Trail does not know. Remove the lock in Settings (Security, \
         Screen lock), and try again.",
    )
    .detail("operation", OPERATION)
    .detail("reason", "unknown_screen_lock")
    .detail("deviceId", context.device_id().as_str())
}

fn enrollment_stuck(step: &str, context: &ToolSessionContext) -> TrailError {
    TrailError::new(
        TrailErrorCode::ActionOutcomeUnknown,
        format!(
            "Fingerprint enrollment stopped at the {step} step in Settings. This device's Settings may differ from \
             the ones Trail knows (API 36); enroll a fingerprint in the Android Settings (Security, Fingerprint) \
             instead."
        ),
    )
    .retryable(true)
    .detail("operation", OPERATION)
    .detail("reason", "fingerprint_enrollment_stuck")
    .detail("step", step)
    .detail("deviceId", context.device_id().as_str())
}
