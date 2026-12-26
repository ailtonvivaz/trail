//! Fingerprint on the Android Emulator: its sensor HAL (`ranchu`) takes a finger from the control
//! endpoint (gRPC `sendFingerprint`), and `dumpsys fingerprint` tells the enrollment, the running
//! authentication and how many touches it accepted or rejected, so every response is read back.
//!
//! Enrolling drives Settings' own screens and removing clears the screen lock
//! (`android_fingerprint_enrollment.rs`).

use std::collections::HashMap;
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use serde::Deserialize;
use tokio::time::Instant;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult, run_to_completion};
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{
    BiometricMatchOutcome, BiometricModality, BiometricPromptProviderPayload, BiometricPromptPurpose,
    BiometricsToolProvider, ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus,
    ToolOperationAvailability, ToolSessionContext,
};

use crate::emulator::AndroidEmulatorToolsProvider;

static LOG: Logger = Logger::new(Area::Android, "environment");

#[async_trait]
impl BiometricsToolProvider for AndroidEmulatorToolsProvider {
    async fn detect_biometric_prompt(
        &self,
        context: &ToolSessionContext,
    ) -> TrailResult<BiometricPromptProviderPayload> {
        let dump = self.fingerprint_dump("detect-prompt", context).await?;
        // Settings enrolling (the user by hand, or Trail's own walk) waits for touches of the
        // finger being enrolled: the system service says so, whatever the screen shows.
        if dump.enrolling {
            return Ok(BiometricPromptProviderPayload {
                active: true,
                modality: BiometricModality::Fingerprint,
                anchor: None,
                purpose: BiometricPromptPurpose::Enrollment,
            });
        }
        // The lock screen listens for a finger too (owner com.android.systemui): that is the
        // device's own unlock, not an app asking, so it is no prompt to answer for an app.
        let app_prompt = dump.authenticating && !dump.authenticating_for_lock_screen;
        // The modality names the waiting prompt's sensor, so no prompt reads as none.
        Ok(BiometricPromptProviderPayload {
            active: app_prompt,
            modality: if app_prompt { BiometricModality::Fingerprint } else { BiometricModality::None },
            anchor: None,
            purpose: BiometricPromptPurpose::Authentication,
        })
    }

    async fn biometric_enrollment(&self, context: &ToolSessionContext) -> TrailResult<bool> {
        Ok(self.fingerprint_dump("get-enrollment", context).await?.enrolled_count > 0)
    }

    async fn biometric_sensor(&self, context: &ToolSessionContext) -> Option<BiometricModality> {
        match self.fingerprint_dump("sensor", context).await {
            Ok(dump) if dump.has_sensor => Some(BiometricModality::Fingerprint),
            Ok(_) => Some(BiometricModality::None),
            Err(error) => {
                LOG.debug("android_biometric_sensor_unavailable", &[("error", LogValue::error(&error))]);
                None
            }
        }
    }

    async fn set_biometric_enrollment(&self, enrolled: bool, context: &ToolSessionContext) -> TrailResult<bool> {
        self.validate(context)?;
        if enrolled { self.enroll_fingerprint(context).await } else { self.remove_fingerprints(context).await }
    }

    async fn respond_to_biometric_prompt(
        &self,
        outcome: BiometricMatchOutcome,
        context: &ToolSessionContext,
    ) -> TrailResult<()> {
        let operation = outcome.as_str();
        let before = self.fingerprint_dump_once_listening(operation, context).await?;
        if !before.has_sensor {
            return Err(self.environment_unsupported_error(
                ToolCapabilityId::Biometrics,
                operation,
                context,
                "This Android Emulator has no fingerprint sensor.",
            ));
        }
        if before.enrolling {
            return self.touch_enrolling_sensor(outcome, before.enrolled_count, context).await;
        }
        if !before.authenticating {
            return Err(TrailError::new(
                TrailErrorCode::TargetNotFound,
                "No biometric prompt is waiting for a finger.",
            )
            .detail("operation", operation));
        }
        if outcome == BiometricMatchOutcome::Match && before.enrolled_count == 0 {
            return Err(self.environment_unsupported_error(
                ToolCapabilityId::Biometrics,
                operation,
                context,
                &format!("No fingerprint is enrolled. {}", enrollment_guidance()),
            ));
        }

        let finger = match outcome {
            BiometricMatchOutcome::Match => Self::MATCHING_FINGER_ID,
            BiometricMatchOutcome::NonMatch => Self::NON_MATCHING_FINGER_ID,
        };
        let control = self.platform.emulator_locator.control(context)?;
        // A touch inside the HAL's back-off after a failure reads as a timed lockout, which
        // SystemUI turns into "Too many attempts" and the PIN bouncer.
        let wait = self.platform.fingerprint_pacer.delay_before_touch(context.device_id());
        if !wait.is_zero() {
            LOG.debug("android_biometric_touch_paced", &[("wait", LogValue::public(wait))]);
            tokio::time::sleep(wait).await;
        }
        let (tools, context) = (self.clone(), context.clone());
        // The HAL keeps the finger down until it is lifted, so a dropped call still lifts it.
        run_to_completion(async move {
            control.send_fingerprint(finger, true).await?;
            let read_back = tools.await_fingerprint_result(outcome, finger, &before, &context).await;
            if let Err(error) = control.send_fingerprint(finger, false).await {
                LOG.debug("android_biometric_finger_lift_failed", &[("error", LogValue::error(&error))]);
            }
            read_back
        })
        .await
    }

    /// Enrolling walks Settings screen by screen (reading the Runner's tree between taps), so it
    /// is not one ordered mutation: an observation inside one would read as stale.
    fn sets_enrollment_through_session_input(&self) -> bool {
        true
    }
}

impl AndroidEmulatorToolsProvider {
    /// The finger Trail touches for a match: Android Studio's Extended Controls default, the one a
    /// fingerprint enrolled through Studio or `adb emu finger touch 1` carries.
    pub(crate) const MATCHING_FINGER_ID: i64 = 1;
    /// A finger no one enrolls by default, touched for a non-match.
    pub(crate) const NON_MATCHING_FINGER_ID: i64 = 10;
    const LISTENING_TIMEOUT: Duration = Duration::from_secs(3);

    /// The finger an enrollment touches: the next one after those already enrolled (Trail enrolls
    /// from finger 1 up), so a second enrollment never repeats one, which Settings refuses
    /// ("Can't complete fingerprint setup"). Finger 1 stays the matching one; the non-matching
    /// finger is never enrolled. The HAL reports only how many are enrolled, not which.
    pub(crate) fn enrollment_finger_id(enrolled_count: i64) -> Option<i64> {
        let finger = Self::MATCHING_FINGER_ID + enrolled_count;
        (finger < Self::NON_MATCHING_FINGER_ID).then_some(finger)
    }

    pub(crate) fn biometrics_capability(&self) -> ToolCapabilityAvailability {
        let host_unavailable = self.platform.tools.is_none();
        let host_diagnostic = host_unavailable.then(|| self.environment_host_unavailable_diagnostic());
        let drives_settings = SafeDiagnostic::new(
            "android_biometric_enrollment_drives_settings",
            format!(
                "Enrolling drives the emulator's Settings screens (screen lock PIN {}); removing clears the screen \
                 lock and sets the same PIN back.",
                Self::ENROLLMENT_PIN
            ),
            vec![
                DiagnosticField::new("providerId", self.id()),
                DiagnosticField::new("capability", ToolCapabilityId::Biometrics.as_str()),
            ],
        );
        let ready = if host_unavailable { ToolCapabilityStatus::Unavailable } else { ToolCapabilityStatus::Ready };
        let degraded =
            if host_unavailable { ToolCapabilityStatus::Unavailable } else { ToolCapabilityStatus::Degraded };
        let enrollment = host_diagnostic.clone().unwrap_or(drives_settings);
        let mut operations: Vec<_> = ["detect-prompt", "get-enrollment", "match", "non-match"]
            .into_iter()
            .map(|operation| ToolOperationAvailability::new(operation, ready, host_diagnostic.clone()))
            .collect();
        operations.push(ToolOperationAvailability::new("set-enrollment", degraded, Some(enrollment.clone())));
        ToolCapabilityAvailability::new(ToolCapabilityId::Biometrics, degraded, operations, Some(enrollment))
    }

    /// One touch of the finger being enrolled: down, held as the Emulator's `ranchu` HAL takes an
    /// enrollment step, lifted. Settings counts the steps; there is no match or failure.
    async fn touch_enrolling_sensor(
        &self,
        outcome: BiometricMatchOutcome,
        enrolled_count: i64,
        context: &ToolSessionContext,
    ) -> TrailResult<()> {
        if outcome != BiometricMatchOutcome::Match {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Settings is enrolling a fingerprint: touch the sensor (match); a non-match does not apply.",
            )
            .detail("operation", outcome.as_str()));
        }
        let Some(finger) = Self::enrollment_finger_id(enrolled_count) else {
            return Err(TrailError::new(
                TrailErrorCode::TargetNotActionable,
                "Every finger Trail can touch is already enrolled; remove fingerprints in Settings first.",
            )
            .detail("operation", outcome.as_str()));
        };
        let control = self.platform.emulator_locator.control(context)?;
        run_to_completion(async move {
            control.send_fingerprint(finger, true).await?;
            tokio::time::sleep(Duration::from_millis(500)).await;
            control.send_fingerprint(finger, false).await
        })
        .await
    }

    async fn await_fingerprint_result(
        &self,
        outcome: BiometricMatchOutcome,
        finger: i64,
        before: &AndroidFingerprintDump,
        context: &ToolSessionContext,
    ) -> TrailResult<()> {
        for _ in 0..20 {
            tokio::time::sleep(Duration::from_millis(100)).await;
            let after = self.fingerprint_dump(outcome.as_str(), context).await?;
            if after.accept_count > before.accept_count {
                self.platform.fingerprint_pacer.record_success(context.device_id());
                if outcome == BiometricMatchOutcome::Match {
                    return Ok(());
                }
                return Err(TrailError::new(
                    TrailErrorCode::TargetNotActionable,
                    format!("Finger {finger} is enrolled, so it matched instead of failing."),
                )
                .detail("finger", finger.to_string()));
            }
            if after.reject_count > before.reject_count {
                self.platform.fingerprint_pacer.record_failure(context.device_id());
                if outcome == BiometricMatchOutcome::NonMatch {
                    return Ok(());
                }
                return Err(TrailError::new(
                    TrailErrorCode::TargetNotActionable,
                    format!(
                        "The prompt rejected finger {finger}: the enrolled fingerprint is another finger. {}",
                        enrollment_guidance()
                    ),
                )
                .detail("finger", finger.to_string()));
            }
        }
        Err(TrailError::new(
            TrailErrorCode::ActionOutcomeUnknown,
            "The fingerprint touch was sent, but the prompt reported no result.",
        )
        .detail("finger", finger.to_string()))
    }

    /// The report once the sensor listens for the prompt on screen. The service lists the prompt
    /// about 0.3 s before that, and a touch in between is lost.
    async fn fingerprint_dump_once_listening(
        &self,
        operation: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<AndroidFingerprintDump> {
        let deadline = Instant::now() + Self::LISTENING_TIMEOUT;
        loop {
            let dump = self.fingerprint_dump(operation, context).await?;
            if !dump.waiting_for_prompt_ui {
                return Ok(dump);
            }
            if Instant::now() >= deadline {
                LOG.debug("android_biometric_sensor_not_listening", &[]);
                return Ok(dump);
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }

    async fn fingerprint_dump(
        &self,
        operation: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<AndroidFingerprintDump> {
        self.validate(context)?;
        let instance = self.require_instance(context).await?;
        let arguments = ["-s", &instance.serial, "shell", "dumpsys", "fingerprint"].map(str::to_owned).to_vec();
        let result = self.run_environment_adb(arguments, operation, context, 1024 * 1024, true).await?;
        AndroidFingerprintDump::parse(&result.standard_output)
    }
}

fn enrollment_guidance() -> String {
    let finger = AndroidEmulatorToolsProvider::MATCHING_FINGER_ID;
    format!(
        "Enroll a fingerprint in the emulator's Settings (Security, Fingerprint), touching the sensor with finger \
         {finger} (`adb emu finger touch {finger}`, or Android Studio's default)."
    )
}

/// What `dumpsys fingerprint` reports: one JSON line of per-sensor counters and the operation the
/// service runs now (`FingerprintAuthenticationClient` while a prompt or the lock screen waits).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidFingerprintDump {
    pub has_sensor: bool,
    pub enrolled_count: i64,
    pub accept_count: i64,
    pub reject_count: i64,
    pub authenticating: bool,
    /// The service waits for the prompt to be drawn before it starts the sensor
    /// (`STATE_WAITING_FOR_COOKIE` of its scheduler, `State: 4`).
    pub waiting_for_prompt_ui: bool,
    /// The running authentication is the lock screen's own (`owner=com.android.systemui`).
    pub authenticating_for_lock_screen: bool,
    /// Settings is enrolling a fingerprint and the sensor waits for the finger
    /// (`Current operation: {… FingerprintEnrollClient, … owner=com.android.settings …}`).
    pub enrolling: bool,
}

#[derive(Deserialize)]
struct Counters {
    prints: Vec<Print>,
}

#[derive(Deserialize)]
struct Print {
    count: i64,
    accept: i64,
    reject: i64,
}

impl AndroidFingerprintDump {
    pub fn parse(output: &str) -> TrailResult<Self> {
        let Some(json) = output.lines().find(|line| line.starts_with('{') && line.contains("\"prints\"")) else {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The Android fingerprint service report has no counters.",
            ));
        };
        let counters: Counters = serde_json::from_str(json).map_err(|error| {
            TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The Android fingerprint service counters are unreadable.",
            )
            .detail("cause", error.to_string())
        })?;
        let current =
            |client: &str| output.lines().find(|line| line.starts_with("Current operation:") && line.contains(client));
        let authentication = current("AuthenticationClient");
        Ok(Self {
            has_sensor: !counters.prints.is_empty(),
            enrolled_count: counters.prints.iter().map(|print| print.count).sum(),
            accept_count: counters.prints.iter().map(|print| print.accept).sum(),
            reject_count: counters.prints.iter().map(|print| print.reject).sum(),
            authenticating: authentication.is_some(),
            waiting_for_prompt_ui: authentication.is_some_and(|line| line.trim_end().ends_with("State: 4")),
            authenticating_for_lock_screen: authentication
                .is_some_and(|line| line.contains("owner=com.android.systemui,")),
            enrolling: current("EnrollClient").is_some(),
        })
    }
}

#[derive(Debug, Clone, Copy)]
struct Streak {
    failures: u32,
    last_failure: Instant,
}

/// Paces fingerprint touches the way the Emulator's `ranchu` HAL expects
/// (`device/generic/goldfish/hals/fingerprint/storage.cpp`): after a failed attempt the next one
/// counts only after 500 ms (1-2 failures in a row), 3 s (3-4) or 10 s (5-9); a touch earlier is a
/// timed lockout. The failure streak ends with a match, or when it expires (10 s, 1 min, 10 min).
/// Measured: non-match then match 450 ms apart gives `onLockoutTimed(50 ms)` and the bouncer.
#[derive(Debug, Default)]
pub struct AndroidFingerprintPacer {
    streaks: Mutex<HashMap<DeviceId, Streak>>,
}

impl AndroidFingerprintPacer {
    pub fn delay_before_touch(&self, device: &DeviceId) -> Duration {
        let mut streaks = self.streaks.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(streak) = streaks.get(device).copied() else { return Duration::ZERO };
        let now = Instant::now();
        if now >= streak.last_failure + Self::expiration(streak.failures) {
            streaks.remove(device);
            return Duration::ZERO;
        }
        let ready = streak.last_failure + Self::backoff(streak.failures) + Duration::from_millis(100);
        ready.saturating_duration_since(now)
    }

    pub fn record_failure(&self, device: &DeviceId) {
        let mut streaks = self.streaks.lock().unwrap_or_else(PoisonError::into_inner);
        let now = Instant::now();
        let failures = streaks
            .get(device)
            .filter(|streak| now < streak.last_failure + Self::expiration(streak.failures))
            .map_or(1, |streak| streak.failures + 1);
        streaks.insert(device.clone(), Streak { failures, last_failure: now });
    }

    pub fn record_success(&self, device: &DeviceId) {
        self.streaks.lock().unwrap_or_else(PoisonError::into_inner).remove(device);
    }

    pub fn backoff(failures: u32) -> Duration {
        match failures {
            0..3 => Duration::from_millis(500),
            3..5 => Duration::from_secs(3),
            _ => Duration::from_secs(10),
        }
    }

    pub fn expiration(failures: u32) -> Duration {
        match failures {
            0..3 => Duration::from_secs(10),
            3..5 => Duration::from_secs(60),
            _ => Duration::from_secs(600),
        }
    }
}
