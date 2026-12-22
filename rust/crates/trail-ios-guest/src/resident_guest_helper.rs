//! A guest tool that stays alive in one Simulator and answers one request per line.
//!
//! `simctl spawn` costs about a second per call, so a tool asked many times a second (the
//! VoiceOver reader: speech, cursor, commands) runs once and talks over its standard input and
//! output: one JSON request per line in, one JSON answer per line out. The tool prints a first
//! line when it is ready. It ends when its standard input closes, so a daemon that dies takes it
//! along.
//!
//! Requests are serialized (one in flight). A process that dies is started again on the next
//! request; a request that times out ends the process, so a late answer never pairs with the next
//! request. A line that is a JSON object with an `event` key is not an answer: it is an
//! unsolicited event, delivered to `events()` and never paired with a request.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use trail_base::{EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::{LOG, SimulatorCommand, with_trail_timeout};
use trail_logging::LogValue;

use crate::guest_helper::IosSimulatorGuestHelper;
use crate::resident_process::{
    IosSimulatorResidentProcess, IosSimulatorResidentProcessLaunching, SubprocessResidentProcessLauncher,
};

/// What one resident run needs from the host: the built tool's arguments and the Simulator.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct IosSimulatorResidentLaunch {
    pub device_udid: String,
    pub arguments: Vec<String>,
}

pub struct IosSimulatorResidentGuestHelperOptions {
    pub xcrun_path: String,
    pub launcher: Arc<dyn IosSimulatorResidentProcessLaunching>,
    pub ready_timeout: Duration,
    pub request_timeout: Duration,
}

impl IosSimulatorResidentGuestHelperOptions {
    pub fn new(xcrun_path: impl Into<String>) -> Self {
        Self {
            xcrun_path: xcrun_path.into(),
            launcher: Arc::new(SubprocessResidentProcessLauncher),
            ready_timeout: Duration::from_secs(15),
            request_timeout: Duration::from_secs(10),
        }
    }
}

type Process = Arc<dyn IosSimulatorResidentProcess>;

#[derive(Default)]
struct State {
    process: Option<Process>,
    launch_count: usize,
    closed: bool,
}

pub struct IosSimulatorResidentGuestHelper {
    helper: IosSimulatorGuestHelper,
    launch: IosSimulatorResidentLaunch,
    options: IosSimulatorResidentGuestHelperOptions,
    /// Held for one request at a time, in arrival order.
    serial: tokio::sync::Mutex<()>,
    state: Mutex<State>,
}

impl IosSimulatorResidentGuestHelper {
    pub fn new(
        helper: IosSimulatorGuestHelper,
        launch: IosSimulatorResidentLaunch,
        options: IosSimulatorResidentGuestHelperOptions,
    ) -> Self {
        Self { helper, launch, options, serial: tokio::sync::Mutex::new(()), state: Mutex::default() }
    }

    /// Processes started since this helper was created; a test and the log read it.
    pub fn launch_count(&self) -> usize {
        self.state().launch_count
    }

    /// Whether a process is running now (it may still have died since).
    pub fn is_running(&self) -> bool {
        self.state().process.is_some()
    }

    /// Sends one request line and returns the answer line. `timeout` overrides the default for a
    /// request known to take longer (a press that navigates waits for the app).
    pub async fn request(&self, line: &str, timeout: Option<Duration>) -> TrailResult<String> {
        assert!(!line.contains('\n'), "A resident helper request is one line.");
        let _turn = self.serial.lock().await;
        self.require_open()?;
        let process = self.running_process().await?;
        if let Err(error) = process.write(line).await {
            // Not delivered: the process is gone, and the request never reached it.
            self.discard(&process, format!("write failed: {error}")).await;
            return Err(unavailable("The iOS Simulator guest helper stopped before the request.", &error));
        }
        // From here the answer might still come: a caller that stops waiting ends the process.
        let abandoned = Abandoned::new(self, Arc::clone(&process));
        let answer = with_trail_timeout(
            timeout.unwrap_or(self.options.request_timeout),
            "ios-guest-helper-request",
            Vec::new(),
            process.next_line(),
        )
        .await;
        abandoned.disarm();
        match answer {
            Ok(Some(answer)) => Ok(answer),
            Ok(None) => {
                self.discard(&process, "ended before answering".to_owned()).await;
                Err(outcome_unknown("The iOS Simulator guest helper ended before answering.", None))
            }
            Err(error) => {
                // A timeout or a broken pipe after the request was written: this process can
                // never answer the next request.
                self.discard(&process, format!("no answer: {error}")).await;
                Err(outcome_unknown("The iOS Simulator guest helper did not answer in time.", Some(&error)))
            }
        }
    }

    /// The unsolicited event lines of the running process (started now if none runs), each as the
    /// tool printed it. The stream ends with that process: a restart, a death or `close`, and the
    /// caller opens it again (the next process may need to be told to send events again).
    pub async fn events(&self) -> TrailResult<EventStream<String>> {
        let _turn = self.serial.lock().await;
        self.require_open()?;
        Ok(self.running_process().await?.events())
    }

    /// Ends the process now; the next request starts a new one.
    pub async fn restart(&self) {
        let _turn = self.serial.lock().await;
        let process = self.state().process.clone();
        if let Some(process) = process {
            self.discard(&process, "restart requested".to_owned()).await;
        }
    }

    /// Ends the process for good, without waiting for a request in flight: that one ends with
    /// the process (its caller gets an unknown outcome) instead of holding the Session's teardown.
    pub async fn close(&self) {
        let process = {
            let mut state = self.state();
            state.closed = true;
            state.process.clone()
        };
        if let Some(process) = process {
            self.discard(&process, "closed".to_owned()).await;
        }
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn require_open(&self) -> TrailResult<()> {
        if self.state().closed {
            return Err(TrailError::new(TrailErrorCode::SessionStale, "The iOS Simulator guest helper was closed."));
        }
        Ok(())
    }

    async fn running_process(&self) -> TrailResult<Process> {
        if let Some(process) = self.state().process.clone() {
            return Ok(process);
        }
        let path = self.helper.ensure_built().await?;
        let mut arguments = vec!["simctl".to_owned(), "spawn".to_owned(), self.launch.device_udid.clone(), path];
        arguments.extend_from_slice(&self.launch.arguments);
        let started =
            self.options.launcher.launch(SimulatorCommand::new(self.options.xcrun_path.clone(), arguments)).await?;
        let launches = {
            let mut state = self.state();
            state.launch_count += 1;
            state.launch_count
        };
        let ready =
            with_trail_timeout(self.options.ready_timeout, "ios-guest-helper-ready", Vec::new(), started.next_line())
                .await
                .and_then(|ready| match ready {
                    Some(line) if is_ready_line(&line) => Ok(()),
                    line => Err(TrailError::new(
                        TrailErrorCode::HostTransportUnavailable,
                        "The iOS Simulator guest helper did not start.",
                    )
                    .retryable(true)
                    .detail("firstLine", prefix(line.as_deref().unwrap_or("<end>")))),
                });
        if let Err(error) = ready {
            started.terminate().await;
            return Err(if error.code == TrailErrorCode::HostTransportUnavailable {
                error
            } else {
                unavailable("The iOS Simulator guest helper did not start.", &error)
            });
        }
        LOG.debug(
            "Resident guest helper started",
            &[
                ("name", LogValue::private(self.helper.recipe().name)),
                ("device", LogValue::id(&self.launch.device_udid)),
                ("launches", LogValue::public(launches)),
            ],
        );
        self.state().process = Some(Arc::clone(&started));
        Ok(started)
    }

    /// Removes `process` when it is still the current one.
    fn forget(&self, process: &Process, reason: &str) {
        {
            let mut state = self.state();
            if state.process.as_ref().is_some_and(|current| Arc::ptr_eq(current, process)) {
                state.process = None;
            }
        }
        LOG.debug(
            "Resident guest helper ended",
            &[
                ("name", LogValue::private(self.helper.recipe().name)),
                ("device", LogValue::id(&self.launch.device_udid)),
                ("reason", LogValue::private(reason)),
            ],
        );
    }

    async fn discard(&self, process: &Process, reason: String) {
        self.forget(process, &reason);
        process.terminate().await;
    }
}

/// Ends the process of a request whose caller was dropped while waiting for the answer.
struct Abandoned<'a> {
    helper: &'a IosSimulatorResidentGuestHelper,
    process: Option<Process>,
}

impl<'a> Abandoned<'a> {
    fn new(helper: &'a IosSimulatorResidentGuestHelper, process: Process) -> Self {
        Self { helper, process: Some(process) }
    }

    fn disarm(mut self) {
        self.process = None;
    }
}

impl Drop for Abandoned<'_> {
    fn drop(&mut self) {
        let Some(process) = self.process.take() else { return };
        self.helper.forget(&process, "no answer: cancelled");
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            runtime.spawn(async move { process.terminate().await });
        }
    }
}

/// The tool's first line: a JSON object with `"ready": true`.
pub fn is_ready_line(line: &str) -> bool {
    serde_json::from_str::<serde_json::Value>(line)
        .is_ok_and(|object| object.get("ready").and_then(crate::json::boolean) == Some(true))
}

fn prefix(text: &str) -> String {
    text.chars().take(512).collect()
}

fn unavailable(message: &str, error: &TrailError) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, message)
        .retryable(true)
        .detail("cause", prefix(&error.to_string()))
}

fn outcome_unknown(message: &str, cause: Option<&TrailError>) -> TrailError {
    let error = TrailError::new(TrailErrorCode::ActionOutcomeUnknown, message);
    match cause {
        Some(cause) => error.detail("cause", prefix(&cause.to_string())),
        None => error,
    }
}
