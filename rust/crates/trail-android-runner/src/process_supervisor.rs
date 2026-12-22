//! Keeps one instrumentation process per device and proves the Runner gone.

use std::collections::HashMap;
use std::path::Path;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use trail_android::command::{AndroidCommand, CommandResult, CommandRunner, CommandTermination, SharedCommandRunner};
use trail_base::{SharedClock, monotonic_deadline};
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_logging::{LogLevel, LogValue};

use crate::connection::LOG;
use crate::process::{
    AndroidRunnerLaunchRequest, AndroidRunnerProcessError, AndroidRunnerProcessExecuting, AndroidRunnerRunningProcess,
};
use crate::runner_handle::RunnerHandle;
use trail_android::AndroidDeviceUserResolver;
use trail_android::{AndroidShellCommand, AndroidShellWord};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AndroidRunnerAbsenceReport {
    pub host_process_terminal: bool,
    pub force_stop_succeeded: bool,
    pub guest_process_absent: bool,
}

impl AndroidRunnerAbsenceReport {
    pub fn resource_absence_proven(&self) -> bool {
        self.host_process_terminal && self.guest_process_absent
    }
}

const ABSENCE_POLL_INTERVAL: Duration = Duration::from_millis(50);

struct Entry {
    request: AndroidRunnerLaunchRequest,
    process: Arc<dyn AndroidRunnerRunningProcess>,
}

type Entries = Arc<Mutex<HashMap<String, Entry>>>;

fn lock(entries: &Entries) -> MutexGuard<'_, HashMap<String, Entry>> {
    entries.lock().unwrap_or_else(PoisonError::into_inner)
}

pub struct AndroidRunnerProcessSupervisor {
    process_executor: Arc<dyn AndroidRunnerProcessExecuting>,
    command_runner: RunnerHandle,
    clock: SharedClock,
    user_resolver: AndroidDeviceUserResolver,
    entries: Entries,
}

impl AndroidRunnerProcessSupervisor {
    pub fn new(
        process_executor: Arc<dyn AndroidRunnerProcessExecuting>,
        command_runner: SharedCommandRunner,
        clock: SharedClock,
    ) -> Self {
        Self {
            process_executor,
            command_runner: RunnerHandle(command_runner),
            clock,
            user_resolver: AndroidDeviceUserResolver::new(),
            entries: Entries::default(),
        }
    }

    /// Starts exactly one supervised `adb shell am instrument` process per serial. An identical
    /// repeated request returns the live handle; a different generation or identity must first
    /// stop the old session instead of silently replacing it.
    pub fn start(
        &self,
        request: AndroidRunnerLaunchRequest,
    ) -> Result<Arc<dyn AndroidRunnerRunningProcess>, AndroidRunnerProcessError> {
        let serial = request.serial.clone();
        let mut entries = lock(&self.entries);
        if let Some(existing) = entries.get(&serial) {
            if existing.request != request {
                return Err(AndroidRunnerProcessError::ConflictingLaunch(SafeDiagnostic::new(
                    "android_runner_launch_conflict",
                    "A different Android Runner launch is already supervised for this device.",
                    vec![DiagnosticField::new("serial", serial)],
                )));
            }
            return Ok(existing.process.clone());
        }

        let process = self.process_executor.start(request.command());
        entries.insert(serial.clone(), Entry { request, process: process.clone() });
        let watched = process.clone();
        let supervised = Arc::downgrade(&self.entries);
        tokio::spawn(async move {
            watched.wait_until_terminal().await;
            if let Some(entries) = supervised.upgrade() {
                let mut entries = lock(&entries);
                if entries.get(&serial).is_some_and(|entry| entry.process.identity() == watched.identity()) {
                    entries.remove(&serial);
                }
            }
            log_outcome(watched.as_ref(), &serial).await;
        });
        Ok(process)
    }

    pub async fn stop(&self, serial: &str) -> bool {
        let entry = lock(&self.entries).remove(serial);
        if let Some(entry) = entry {
            entry.process.terminate().await;
        }
        true
    }

    /// Stops the host-side `adb` child, force-stops the guest package, then proves no package
    /// process remains. A transport failure is an error, never evidence of absence.
    ///
    /// Boxed so that it stays `Send` inside the teardown tasks that await it.
    pub fn stop_and_prove_absence<'a>(
        &'a self,
        adb_path: &'a Path,
        serial: &'a str,
        guest_serial: Option<&'a str>,
        timeout: Duration,
    ) -> Pin<Box<dyn Future<Output = Result<AndroidRunnerAbsenceReport, AndroidRunnerProcessError>> + Send + 'a>> {
        Box::pin(self.prove_absence(adb_path, serial, guest_serial, timeout))
    }

    async fn prove_absence(
        &self,
        adb_path: &Path,
        serial: &str,
        guest_serial: Option<&str>,
        timeout: Duration,
    ) -> Result<AndroidRunnerAbsenceReport, AndroidRunnerProcessError> {
        // The host process is keyed by the serial the generation launched with; the guest commands
        // may ride another route of the same device (recovery after a cable pull).
        let guest_serial = guest_serial.unwrap_or(serial);
        let deadline = monotonic_deadline(timeout, self.clock.now());
        let host_process_terminal = self.stop(serial).await;
        let user = self.user_resolver.current(adb_path, guest_serial, &self.command_runner).await;

        let mut words: Vec<AndroidShellWord> = vec!["am".into(), "force-stop".into()];
        words.extend(user.words());
        words.push(AndroidShellWord::value(AndroidRunnerLaunchRequest::RUNNER_APPLICATION_ID));
        let mut arguments = vec!["-s".to_owned(), guest_serial.to_owned()];
        arguments.extend(AndroidShellCommand::new(words).adb_arguments());
        let force_stop = self.run_adb(adb_path, arguments, deadline, "force-stop").await?;

        let guest_process_absent = self.poll_guest_process_absence(adb_path, guest_serial, deadline).await?;
        Ok(AndroidRunnerAbsenceReport {
            host_process_terminal,
            force_stop_succeeded: force_stop.termination.succeeded(),
            guest_process_absent,
        })
    }

    async fn run_adb(
        &self,
        adb_path: &Path,
        arguments: Vec<String>,
        deadline: u64,
        operation: &str,
    ) -> Result<CommandResult, AndroidRunnerProcessError> {
        let serial = arguments.get(1).cloned().unwrap_or_else(|| "unknown".to_owned());
        let mut command = AndroidCommand::new(adb_path.to_path_buf(), arguments);
        command.output_limit_bytes = 64 * 1024;
        let remaining = Duration::from_nanos(deadline.saturating_sub(self.clock.now()));
        self.command_runner.run(command, remaining).await.map_err(|error| {
            AndroidRunnerProcessError::AbsenceUnproven(SafeDiagnostic::new(
                "android_runner_absence_transport_unavailable",
                "ADB was unavailable while proving Android Runner process absence.",
                vec![
                    DiagnosticField::new("serial", serial),
                    DiagnosticField::new("operation", operation),
                    DiagnosticField::new("causeType", error.code()),
                ],
            ))
        })
    }

    async fn poll_guest_process_absence(
        &self,
        adb_path: &Path,
        serial: &str,
        deadline: u64,
    ) -> Result<bool, AndroidRunnerProcessError> {
        while self.clock.now() < deadline {
            let arguments = ["-s", serial, "shell", "pidof", AndroidRunnerLaunchRequest::RUNNER_APPLICATION_ID]
                .map(str::to_owned)
                .to_vec();
            let probe = self.run_adb(adb_path, arguments, deadline, "pidof").await?;
            let output = probe.standard_output.trim();
            let error = probe.standard_error.trim();
            match probe.termination {
                CommandTermination::Exited(0) if error.is_empty() => {
                    if output.is_empty() {
                        return Ok(true);
                    }
                }
                CommandTermination::Exited(1) if output.is_empty() && error.is_empty() => return Ok(true),
                _ => {
                    return Err(AndroidRunnerProcessError::AbsenceUnproven(SafeDiagnostic::new(
                        "android_runner_absence_probe_failed",
                        "ADB could not prove Android Runner process absence.",
                        vec![DiagnosticField::new("serial", serial), DiagnosticField::new("operation", "pidof")],
                    )));
                }
            }

            let now = self.clock.now();
            if now >= deadline {
                break;
            }
            self.clock.sleep_until(monotonic_deadline(ABSENCE_POLL_INTERVAL, now).min(deadline)).await;
        }
        Ok(false)
    }
}

/// Says how the Runner's instrumentation ended. The Runner reports why it closed only in the result
/// `am instrument -w` prints, so a generation that ends on its own would otherwise leave no trace.
async fn log_outcome(process: &dyn AndroidRunnerRunningProcess, serial: &str) {
    match process.wait().await {
        Ok(result) => {
            let outcome = AndroidRunnerInstrumentationOutcome::parse(&result.standard_output);
            let reason = outcome.exit_reason(result.termination, &result.standard_error);
            let (termination, status) = match result.termination {
                CommandTermination::Exited(code) => ("exited", code),
                CommandTermination::Signaled(signal) => ("signaled", signal),
            };
            let level = match reason {
                AndroidRunnerExitReason::ClosedCleanly | AndroidRunnerExitReason::Signaled => LogLevel::Debug,
                _ => LogLevel::Notice,
            };
            let text = |value: &Option<String>| LogValue::private(value.as_deref().unwrap_or("none"));
            LOG.log(
                level,
                "android_runner_instrumentation_ended",
                &[
                    ("serial", LogValue::id(serial)),
                    ("reason", LogValue::public(reason.as_str())),
                    ("termination", LogValue::public(termination)),
                    ("status", LogValue::public(status)),
                    ("code", text(&outcome.code)),
                    ("closed", text(&outcome.closed)),
                    ("errorType", text(&outcome.error_type)),
                    ("message", text(&outcome.message)),
                ],
            );
        }
        Err(error) => LOG.debug(
            "android_runner_instrumentation_outcome_unreadable",
            &[("serial", LogValue::id(serial)), ("error", LogValue::error(&error))],
        ),
    }
}

/// Closed classification of how a Runner instrumentation process ended, safe for release logs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidRunnerExitReason {
    /// The Runner closed its generation cleanly (`closed=true`).
    ClosedCleanly,
    /// The installed Runner rejected `buildIdentity` or `artifactGeneration` (another Trail's
    /// build).
    BuildMismatch,
    /// The installed Runner rejected its launch arguments.
    InvalidArguments,
    /// The Runner closed after a private protocol violation.
    ProtocolError,
    /// The Runner closed because an input action's outcome became unknown.
    InputOutcomeUnknown,
    /// `am instrument` could not find the Runner package or instrumentation component.
    InstrumentationMissing,
    /// Android reported that the Runner process crashed (`shortMsg=Process crashed.` / native
    /// crash).
    ProcessCrashed,
    /// The Runner ended with an uncaught exception (`closed=false`).
    RunnerException,
    /// The host `adb` child was terminated by a signal (normal teardown or external kill).
    Signaled,
    /// The process exited without reporting an instrumentation outcome (force-stop, adb drop).
    ExitedWithoutOutcome,
}

impl AndroidRunnerExitReason {
    pub const ALL: [Self; 10] = [
        Self::ClosedCleanly,
        Self::BuildMismatch,
        Self::InvalidArguments,
        Self::ProtocolError,
        Self::InputOutcomeUnknown,
        Self::InstrumentationMissing,
        Self::ProcessCrashed,
        Self::RunnerException,
        Self::Signaled,
        Self::ExitedWithoutOutcome,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::ClosedCleanly => "closed_cleanly",
            Self::BuildMismatch => "build_mismatch",
            Self::InvalidArguments => "invalid_arguments",
            Self::ProtocolError => "protocol_error",
            Self::InputOutcomeUnknown => "input_outcome_unknown",
            Self::InstrumentationMissing => "instrumentation_missing",
            Self::ProcessCrashed => "process_crashed",
            Self::RunnerException => "runner_exception",
            Self::Signaled => "signaled",
            Self::ExitedWithoutOutcome => "exited_without_outcome",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|reason| reason.as_str() == raw)
    }
}

/// The result `am instrument -w` prints when the Runner's instrumentation finishes: its result code
/// and the keys the Runner puts in its result bundle (`closed`, and on failure `errorType` and
/// `message`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AndroidRunnerInstrumentationOutcome {
    pub code: Option<String>,
    pub closed: Option<String>,
    pub error_type: Option<String>,
    pub message: Option<String>,
    pub short_message: Option<String>,
    pub instrumentation_failed: bool,
}

const MISSING_INSTRUMENTATION: &str = "Unable to find instrumentation info";

impl AndroidRunnerInstrumentationOutcome {
    pub fn parse(output: &str) -> Self {
        let mut results = HashMap::new();
        let mut code = None;
        let mut instrumentation_failed = false;
        for line in output.split(['\n', '\r']).filter(|line| !line.is_empty()) {
            if line.contains("INSTRUMENTATION_FAILED:") || line.contains(MISSING_INSTRUMENTATION) {
                instrumentation_failed = true;
            }
            if let Some(value) = line.strip_prefix("INSTRUMENTATION_CODE:") {
                code = Some(value.trim().to_owned());
            } else if let Some((key, value)) =
                line.strip_prefix("INSTRUMENTATION_RESULT:").and_then(|entry| entry.trim().split_once('='))
            {
                results.insert(key.to_owned(), value.to_owned());
            }
        }
        Self {
            code,
            closed: results.remove("closed"),
            error_type: results.remove("errorType"),
            message: results.remove("message"),
            short_message: results.remove("shortMsg"),
            instrumentation_failed,
        }
    }

    /// Maps the parsed instrumentation output and process termination into a closed public reason.
    pub fn exit_reason(&self, termination: CommandTermination, standard_error: &str) -> AndroidRunnerExitReason {
        use AndroidRunnerExitReason as Reason;
        if self.closed.as_deref() == Some("true") {
            return Reason::ClosedCleanly;
        }
        if self.instrumentation_failed
            || standard_error.contains("INSTRUMENTATION_FAILED:")
            || standard_error.contains(MISSING_INSTRUMENTATION)
            || self.short_message.as_deref().is_some_and(|message| message.contains(MISSING_INSTRUMENTATION))
        {
            return Reason::InstrumentationMissing;
        }
        let error_type = self.error_type.as_deref();
        if error_type == Some("java.lang.IllegalArgumentException") {
            let names_identity = self
                .message
                .as_deref()
                .is_some_and(|message| message.contains("buildIdentity") || message.contains("artifactGeneration"));
            return if names_identity { Reason::BuildMismatch } else { Reason::InvalidArguments };
        }
        if error_type.is_some_and(|name| name.ends_with("RunnerProtocolException")) {
            return Reason::ProtocolError;
        }
        if error_type.is_some_and(|name| name.ends_with("RunnerInputOutcomeUnknownException")) {
            return Reason::InputOutcomeUnknown;
        }
        if self.short_message.as_deref().is_some_and(|message| {
            let message = message.to_lowercase();
            message.contains("process crashed") || message.contains("native crash")
        }) {
            return Reason::ProcessCrashed;
        }
        if self.closed.as_deref() == Some("false") || error_type.is_some() {
            return Reason::RunnerException;
        }
        match termination {
            CommandTermination::Signaled(_) => Reason::Signaled,
            CommandTermination::Exited(_) => Reason::ExitedWithoutOutcome,
        }
    }
}
