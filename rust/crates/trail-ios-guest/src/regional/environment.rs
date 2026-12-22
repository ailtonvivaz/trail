//! The parts of a booted Simulator's regional state that live in its `launchd_sim`: the time zone
//! every process starts with, and SpringBoard, which reads language, region and time zone only
//! when it starts.
//!
//! Every call crosses into the guest through `simctl spawn` (about 0.3–1 s each).

use std::collections::HashMap;
use std::sync::{LazyLock, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use tokio::time::Instant;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::{
    IosSimulatorConfiguration, SharedCommandExecutor, SimulatorCommand, SimulatorCommandResult,
    SimulatorCommandTermination,
};
use trail_logging::{Area, LogValue, Logger};

use super::record_files::{IosSimulatorTimeZoneFiles, IosSimulatorTimeZoneRecord};
use super::support::IosSimulatorRegionalSupport;
use crate::guest_helper::{IosSimulatorGuestHelper, IosSimulatorGuestHelperRecipe};

static LOG: Logger = Logger::new(Area::Ios, "regional.environment");

/// Per-spawn bound of the best-effort restore at Session open.
const RESTORE_CALL_TIMEOUT: Duration = Duration::from_secs(5);
const RESTORE_RETURN_TIMEOUT: Duration = Duration::from_secs(10);
const SPRING_BOARD_TARGET: &str = "system/com.apple.SpringBoard";
const SUPPORT_RETRY_INTERVAL: Duration = Duration::from_secs(60);

static SUPPORT_CACHE: LazyLock<Mutex<HashMap<String, IosSimulatorRegionalSupport>>> = LazyLock::new(Mutex::default);
static SUPPORT_FAILURES: LazyLock<Mutex<HashMap<String, Instant>>> = LazyLock::new(Mutex::default);

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[derive(Clone)]
pub struct IosSimulatorRegionalEnvironment {
    xcrun_path: String,
    command_executor: SharedCommandExecutor,
    files: IosSimulatorTimeZoneFiles,
    poll_interval: Duration,
    call_timeout: Duration,
    support_helper: IosSimulatorGuestHelper,
}

impl IosSimulatorRegionalEnvironment {
    /// SpringBoard back and running after a restart, measured at 3–6 s for the notification reset.
    pub const SPRING_BOARD_RETURN_TIMEOUT: Duration = Duration::from_secs(30);

    pub const SUPPORT_RECIPE: IosSimulatorGuestHelperRecipe = IosSimulatorGuestHelperRecipe {
        name: "trail-sim-regional-support",
        source: Some(include_str!(
            "../../../../../Sources/Platforms/iOS/TrailIOSSimulator/Resources/trail-sim-regional-support.m"
        )),
        version: "v1",
        frameworks: &["Foundation"],
        entitlements: &[],
        deployment_target: IosSimulatorGuestHelperRecipe::DEFAULT_DEPLOYMENT_TARGET,
    };

    pub fn new(configuration: &IosSimulatorConfiguration, command_executor: SharedCommandExecutor) -> Self {
        Self::with_timing(configuration, command_executor, Duration::from_millis(250), Duration::from_secs(30))
    }

    pub fn with_timing(
        configuration: &IosSimulatorConfiguration,
        command_executor: SharedCommandExecutor,
        poll_interval: Duration,
        call_timeout: Duration,
    ) -> Self {
        Self {
            xcrun_path: configuration.xcrun_path.clone(),
            files: IosSimulatorTimeZoneFiles::new(&configuration.data_directory),
            poll_interval,
            call_timeout,
            support_helper: IosSimulatorGuestHelper::new(
                Self::SUPPORT_RECIPE,
                configuration.clone(),
                command_executor.clone(),
            ),
            command_executor,
        }
    }

    /// The `TZ` new processes get, or `None` when none is set (the device follows the Mac's zone).
    pub async fn time_zone(&self, udid: &str, timeout: Option<Duration>) -> TrailResult<Option<String>> {
        let result = self.spawn(udid, &["launchctl", "getenv", "TZ"], timeout).await?;
        // `getenv` of an unset variable prints nothing; launchctl's exit code is not a contract,
        // so a failure without any output is "unset". A failure that says something is real.
        if !result.termination.succeeded() {
            let silent = result.standard_output.trim().is_empty() && result.standard_error.trim().is_empty();
            if !silent {
                return Err(Self::failed("read the time zone", &result));
            }
            LOG.debug(
                "launchctl getenv TZ failed without output; reading it as unset",
                &[("udid", LogValue::id(udid)), ("cause", LogValue::private(reason(&result)))],
            );
            return Ok(None);
        }
        let value = result.standard_output.trim();
        Ok((!value.is_empty()).then(|| value.to_owned()))
    }

    /// Sets (or, with `None`, clears) the time zone of the processes started from now on, and
    /// records it so a reboot does not lose it. Running processes keep theirs until restarted.
    pub async fn set_time_zone(&self, identifier: Option<&str>, device_id: &DeviceId) -> TrailResult<()> {
        let udid = device_id.native_identifier();
        let arguments = match identifier {
            Some(identifier) => vec!["launchctl", "setenv", "TZ", identifier],
            None => vec!["launchctl", "unsetenv", "TZ"],
        };
        let result = self.spawn(udid, &arguments, None).await?;
        if !result.termination.succeeded() {
            return Err(Self::failed("set the time zone", &result));
        }
        match identifier {
            Some(identifier) => self
                .files
                .save(&IosSimulatorTimeZoneRecord { time_zone: identifier.to_owned(), boot_identity: None }, device_id),
            None => self.files.remove(device_id),
        }
        .map_err(|error| record_failed(&error))
    }

    /// Puts back the time zone Trail set before this boot. Runs when a Session opens, before
    /// anything launches the app under test. Best effort: a failure is logged and the device
    /// keeps the Mac's zone, which `regional get` then reports as it is.
    pub async fn restore_time_zone(&self, device_id: &DeviceId, boot_identity: &str) {
        let record = match self.files.load(device_id) {
            Ok(record) => record,
            Err(error) => {
                LOG.notice(
                    "Unreadable time zone record",
                    &[("device", LogValue::id(device_id.as_str())), ("cause", LogValue::error(&error))],
                );
                return;
            }
        };
        let Some(record) = record.filter(|record| record.boot_identity.as_deref() != Some(boot_identity)) else {
            return;
        };
        if let Err(error) = self.put_back(&record, device_id, boot_identity).await {
            LOG.notice(
                "Could not restore time zone",
                &[
                    ("device", LogValue::id(device_id.as_str())),
                    ("zone", LogValue::private(&record.time_zone)),
                    ("cause", LogValue::error(&error)),
                ],
            );
        }
    }

    async fn put_back(
        &self,
        record: &IosSimulatorTimeZoneRecord,
        device_id: &DeviceId,
        boot_identity: &str,
    ) -> TrailResult<()> {
        let udid = device_id.native_identifier();
        // Runs while a Session opens: a stuck guest must not hold the open for the 30 s calls.
        let timeout = Some(RESTORE_CALL_TIMEOUT);
        if self.time_zone(udid, timeout).await?.as_deref() != Some(record.time_zone.as_str()) {
            let result = self.spawn(udid, &["launchctl", "setenv", "TZ", &record.time_zone], timeout).await?;
            if !result.termination.succeeded() {
                return Err(Self::failed("restore the time zone", &result));
            }
            // SpringBoard started before the zone was back; it draws the clock.
            self.restart_home_screen(udid, RESTORE_RETURN_TIMEOUT, timeout).await?;
            LOG.info(
                "Restored time zone",
                &[("device", LogValue::id(device_id.as_str())), ("zone", LogValue::private(&record.time_zone))],
            );
        }
        let confirmed = IosSimulatorTimeZoneRecord {
            time_zone: record.time_zone.clone(),
            boot_identity: Some(boot_identity.to_owned()),
        };
        self.files.save(&confirmed, device_id).map_err(|error| record_failed(&error))
    }

    /// Restarts SpringBoard and returns once a new SpringBoard process is running. The apps that
    /// were running end with it.
    pub async fn restart_home_screen(
        &self,
        udid: &str,
        return_timeout: Duration,
        call_timeout: Option<Duration>,
    ) -> TrailResult<()> {
        let before = self.spring_board_process_id(udid, call_timeout).await?;
        let result = self.spawn(udid, &["launchctl", "kickstart", "-k", SPRING_BOARD_TARGET], call_timeout).await?;
        if !result.termination.succeeded() {
            return Err(Self::failed("restart SpringBoard", &result));
        }
        let deadline = Instant::now() + return_timeout;
        loop {
            let now = self.spring_board_process_id(udid, call_timeout).await?;
            if now.is_some() && now != before {
                return Ok(());
            }
            if Instant::now() >= deadline {
                return Err(TrailError::new(
                    TrailErrorCode::ActionOutcomeUnknown,
                    "SpringBoard did not come back after the restart.",
                )
                .retryable(true)
                .detail("deviceId", udid));
            }
            LOG.debug(
                "SpringBoard not back yet",
                &[
                    ("udid", LogValue::id(udid)),
                    ("before", LogValue::private(before.map_or_else(|| "none".to_owned(), |pid| pid.to_string()))),
                ],
            );
            tokio::time::sleep(self.poll_interval).await;
        }
    }

    /// The running SpringBoard's pid, `None` while it is not running.
    pub async fn spring_board_process_id(&self, udid: &str, timeout: Option<Duration>) -> TrailResult<Option<i32>> {
        let result = self.spawn(udid, &["launchctl", "print", SPRING_BOARD_TARGET], timeout).await?;
        if !result.termination.succeeded() {
            // Between the kill and the new launch the service can be briefly absent.
            LOG.debug(
                "SpringBoard service not printable",
                &[("udid", LogValue::id(udid)), ("cause", LogValue::private(reason(&result)))],
            );
            return Ok(None);
        }
        Ok(Self::running_process_id(&result.standard_output))
    }

    /// The `pid = N` of a `launchctl print` whose `state = running`.
    pub fn running_process_id(output: &str) -> Option<i32> {
        let mut running = false;
        let mut pid = None;
        for line in output.split('\n') {
            let trimmed = line.trim();
            if trimmed == "state = running" {
                running = true;
            }
            if pid.is_none()
                && let Some(value) = trimmed.strip_prefix("pid = ")
            {
                pid = value.parse().ok();
            }
        }
        pid.filter(|_| running)
    }

    /// The languages, regions and time zones the device's runtime offers, asked inside the guest
    /// (the lists are the runtime's own Foundation and zone database, not the Mac's). Read once per
    /// device (the runtime does not change while it exists); `None` when the guest could not answer
    /// (logged), so a client falls back to its own lists instead of an empty menu.
    pub async fn supported_lists(&self, udid: &str) -> Option<IosSimulatorRegionalSupport> {
        if let Some(cached) = lock(&SUPPORT_CACHE).get(udid) {
            return Some(cached.clone());
        }
        // A guest that could not answer is not asked on every read (each try is a `simctl spawn`,
        // the first a build).
        if lock(&SUPPORT_FAILURES).get(udid).is_some_and(|failed| failed.elapsed() < SUPPORT_RETRY_INTERVAL) {
            return None;
        }
        let failed = || {
            lock(&SUPPORT_FAILURES).insert(udid.to_owned(), Instant::now());
            None
        };
        let result = match self.support_helper.run(udid, &[]).await {
            Ok(result) => result,
            Err(error) => {
                LOG.debug(
                    "Could not ask the simulator its regional lists",
                    &[("udid", LogValue::id(udid)), ("cause", LogValue::error(&error))],
                );
                return failed();
            }
        };
        let support =
            result.succeeded().then(|| IosSimulatorRegionalSupport::from_json(&result.standard_output)).flatten();
        let Some(support) = support else {
            LOG.debug(
                "The simulator's regional lists did not read",
                &[
                    ("udid", LogValue::id(udid)),
                    ("exit", LogValue::public(result.exit_code.unwrap_or(-1))),
                    ("stderr", LogValue::private(&result.standard_error)),
                ],
            );
            return failed();
        };
        lock(&SUPPORT_CACHE).insert(udid.to_owned(), support.clone());
        Some(support)
    }

    /// Runs `arguments` inside the guest (`simctl spawn`); a nonzero exit comes back as data.
    /// `timeout` overrides the default bound for a best-effort caller.
    pub async fn spawn(
        &self,
        udid: &str,
        arguments: &[&str],
        timeout: Option<Duration>,
    ) -> TrailResult<SimulatorCommandResult> {
        let mut all = vec!["simctl", "spawn", udid];
        all.extend_from_slice(arguments);
        let command = SimulatorCommand::new(self.xcrun_path.clone(), all).output_limit_bytes(1_024 * 1_024);
        self.command_executor.run(command, timeout.unwrap_or(self.call_timeout)).await
    }

    pub fn failed(operation: &str, result: &SimulatorCommandResult) -> TrailError {
        TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            format!("Could not {operation} in the iOS Simulator."),
        )
        .retryable(true)
        .detail("cause", reason(result))
    }
}

fn reason(result: &SimulatorCommandResult) -> String {
    let text = if result.standard_error.is_empty() { &result.standard_output } else { &result.standard_error };
    let trimmed = text.trim();
    if !trimmed.is_empty() {
        return trimmed.chars().take(200).collect();
    }
    match result.termination {
        SimulatorCommandTermination::Exited(code) => format!("exited {code}"),
        SimulatorCommandTermination::Signaled(signal) => format!("signaled {signal}"),
    }
}

fn record_failed(error: &std::io::Error) -> TrailError {
    TrailError::new(TrailErrorCode::Internal, "The time zone record could not be written.")
        .detail("cause", error.to_string())
}
