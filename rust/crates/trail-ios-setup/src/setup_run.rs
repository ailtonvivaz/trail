//! The steps: `xcodebuild -downloadPlatform` for the runtime, `simctl create` for the device.

use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;

use trail_base::EventStream;
use trail_device::{
    PlatformSetupFailureClass, PlatformSetupPhase, PlatformSetupProgress, PlatformSetupProgressSink,
    PlatformSetupRunError, PlatformSetupRunFailure, PlatformSetupRunInput,
};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use crate::download_output_parser::{XcodeDownloadLineEvent, XcodeDownloadOutputParser, classify_download_failure};
use crate::probe_models::RuntimeList;
use crate::process_launching::{
    SetupProcessChunk, SetupProcessExit, SetupProcessHandle, SetupProcessSpec, SetupProcessStream,
};
use crate::provider::IosPlatformSetupProvider;
use crate::tool_running::XcodeToolInvocation;

const FAILURE_TAIL_LINES: usize = 20;
const FAILURE_DETAIL_LIMIT: usize = 400;
const CREATE_TIMEOUT: Duration = Duration::from_secs(60);

/// How long a cancelled setup process gets at each step before the next, harder signal.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct SetupCancellationTimings {
    /// SIGINT, then this long until SIGTERM.
    pub interrupt_to_terminate: Duration,
    /// SIGTERM, then this long until SIGKILL.
    pub terminate_to_kill: Duration,
}

impl SetupCancellationTimings {
    pub const STANDARD: Self =
        Self { interrupt_to_terminate: Duration::from_secs(5), terminate_to_kill: Duration::from_secs(5) };
}

/// Ends the process when the step is dropped before the process ended: SIGINT to its group at once,
/// SIGTERM and SIGKILL if it is still alive after each timeout.
struct CancelEscalation {
    handle: Option<Arc<dyn SetupProcessHandle>>,
    timings: SetupCancellationTimings,
}

impl CancelEscalation {
    fn disarm(mut self) {
        self.handle = None;
    }
}

impl Drop for CancelEscalation {
    fn drop(&mut self) {
        let Some(handle) = self.handle.take() else { return };
        handle.signal_group(libc::SIGINT);
        // Without a runtime there is nobody to wait.
        let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
        let timings = self.timings;
        runtime.spawn(async move {
            let exited = |wait| tokio::time::timeout(wait, handle.wait_for_exit());
            if exited(timings.interrupt_to_terminate).await.is_err() {
                LOG.debug("Setup process ignored SIGINT; sending SIGTERM.", &[]);
                handle.signal_group(libc::SIGTERM);
                if exited(timings.terminate_to_kill).await.is_err() {
                    LOG.debug("Setup process ignored SIGTERM; sending SIGKILL.", &[]);
                    handle.signal_group(libc::SIGKILL);
                }
            }
        });
    }
}

/// Splits streamed bytes into lines at `\r` and `\n`: `xcodebuild` redraws its progress line with
/// carriage returns, so a "line" ends at either. Empty lines are dropped.
#[derive(Debug, Default)]
pub(crate) struct SetupLineSplitter {
    pending: Vec<u8>,
}

impl SetupLineSplitter {
    pub fn feed(&mut self, data: &[u8]) -> Vec<String> {
        let mut lines = Vec::new();
        for &byte in data {
            if byte == b'\n' || byte == b'\r' {
                lines.extend(self.flush());
            } else {
                self.pending.push(byte);
            }
        }
        lines
    }

    pub fn flush(&mut self) -> Option<String> {
        if self.pending.is_empty() {
            return None;
        }
        let line = String::from_utf8_lossy(&self.pending).into_owned();
        self.pending.clear();
        Some(line)
    }
}

/// The last `count` characters of `text`.
pub(crate) fn suffix(text: &str, count: usize) -> &str {
    let start = count.checked_sub(1).and_then(|back| text.char_indices().rev().nth(back));
    match start {
        Some((start, _)) => &text[start..],
        None if count == 0 => "",
        None => text,
    }
}

#[derive(Default)]
struct ConsumedOutput {
    already_installed: bool,
    standard_output_tail: Vec<String>,
    standard_error_tail: Vec<String>,
}

impl ConsumedOutput {
    fn take(&mut self, line: String, stream: SetupProcessStream, progress: &PlatformSetupProgressSink) {
        let event = XcodeDownloadOutputParser::default().parse(&line);
        let tail = match stream {
            SetupProcessStream::StandardOutput => &mut self.standard_output_tail,
            SetupProcessStream::StandardError => &mut self.standard_error_tail,
        };
        tail.push(line);
        if tail.len() > FAILURE_TAIL_LINES * 4 {
            tail.drain(..FAILURE_TAIL_LINES);
        }
        match event {
            Some(XcodeDownloadLineEvent::Progress(update)) => progress(update),
            Some(XcodeDownloadLineEvent::AlreadyInstalled) => self.already_installed = true,
            Some(XcodeDownloadLineEvent::Finished) => {
                progress(PlatformSetupProgress::new(PlatformSetupPhase::Installing));
            }
            None => {}
        }
    }

    fn failure(&self, exit_code: Option<i32>) -> PlatformSetupRunFailure {
        let last = |lines: &[String]| lines[lines.len().saturating_sub(FAILURE_TAIL_LINES)..].join("\n");
        let combined = [last(&self.standard_error_tail), last(&self.standard_output_tail)]
            .into_iter()
            .filter(|tail| !tail.is_empty())
            .collect::<Vec<_>>()
            .join("\n");
        let class = classify_download_failure(exit_code, &combined, false);
        failed(class, suffix(&combined, FAILURE_DETAIL_LIMIT))
    }
}

async fn consume(mut output: EventStream<SetupProcessChunk>, progress: &PlatformSetupProgressSink) -> ConsumedOutput {
    let mut result = ConsumedOutput::default();
    let mut standard_output = SetupLineSplitter::default();
    let mut standard_error = SetupLineSplitter::default();
    while let Some(chunk) = output.next().await {
        let splitter = match chunk.stream {
            SetupProcessStream::StandardOutput => &mut standard_output,
            SetupProcessStream::StandardError => &mut standard_error,
        };
        for line in splitter.feed(&chunk.data) {
            result.take(line, chunk.stream, progress);
        }
    }
    if let Some(line) = standard_output.flush() {
        result.take(line, SetupProcessStream::StandardOutput, progress);
    }
    if let Some(line) = standard_error.flush() {
        result.take(line, SetupProcessStream::StandardError, progress);
    }
    result
}

fn failed(class: PlatformSetupFailureClass, detail: impl Into<String>) -> PlatformSetupRunFailure {
    PlatformSetupRunError::failed(class, detail).into()
}

fn download_arguments(build: Option<&str>) -> Vec<String> {
    let mut arguments: Vec<String> =
        ["-downloadPlatform", "iOS", "-architectureVariant", "arm64"].map(str::to_owned).to_vec();
    if let Some(build) = build.filter(|build| !build.is_empty()) {
        arguments.extend(["-buildVersion".to_owned(), build.to_owned()]);
    }
    arguments
}

/// `simctl create <name> <device type> [<runtime>]`; created in CoreSimulator's default device set
/// (no `--set`), the one Trail lists and watches.
pub(crate) fn create_arguments(name: &str, device_type_id: &str, runtime_id: Option<&str>) -> Vec<String> {
    let mut arguments = ["simctl", "create", name, device_type_id].map(str::to_owned).to_vec();
    arguments.extend(runtime_id.map(str::to_owned));
    arguments
}

/// `com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro` -> `iPhone 18 Pro`.
pub(crate) fn default_device_name(device_type_id: &str) -> String {
    let last = device_type_id.split('.').rfind(|part| !part.is_empty()).unwrap_or(device_type_id);
    last.replace('-', " ")
}

impl IosPlatformSetupProvider {
    pub(crate) async fn download(
        &self,
        input: &PlatformSetupRunInput,
        progress: &PlatformSetupProgressSink,
    ) -> Result<(), PlatformSetupRunFailure> {
        let developer_directory = self.resolved_developer_directory().await?;
        // A stable locale for the child where `xcodebuild` honours it; the parser also accepts the
        // Mac's own locale (decimal comma).
        let environment = BTreeMap::from(
            [("LANG", "en_US.UTF-8"), ("LC_ALL", "en_US.UTF-8"), ("DEVELOPER_DIR", &developer_directory)]
                .map(|(key, value)| (key.to_owned(), value.to_owned())),
        );
        // A version names its build through the same catalog detection uses.
        let mut build = input.build.clone();
        if build.is_none() && input.system_version.is_some() {
            build = self.detect_entry(input).await.system.and_then(|system| system.build);
        }
        let spec = SetupProcessSpec {
            executable: "xcodebuild".to_owned(),
            arguments: download_arguments(build.as_deref()),
            environment,
        };
        let process = self.parts.launcher.launch(&spec).map_err(|error| {
            LOG.debug("xcodebuild -downloadPlatform did not launch", &[("error", LogValue::error(&error))]);
            failed(classify_download_failure(None, "", true), "xcodebuild did not launch")
        })?;
        let escalation = CancelEscalation { handle: Some(process.handle.clone()), timings: self.parts.cancellation };

        progress(PlatformSetupProgress::new(PlatformSetupPhase::Preparing));
        let consumed = consume(process.output, progress).await;
        let exit = process.handle.wait_for_exit().await;
        escalation.disarm();

        if consumed.already_installed {
            return Ok(());
        }
        match exit {
            SetupProcessExit::Exited(0) => Ok(()),
            SetupProcessExit::Exited(code) => Err(consumed.failure(Some(code))),
            SetupProcessExit::Signaled(signal) => {
                LOG.debug("xcodebuild -downloadPlatform ended by a signal", &[("signal", LogValue::public(signal))]);
                Err(consumed.failure(None))
            }
        }
    }

    pub(crate) async fn create_device(&self, input: &PlatformSetupRunInput) -> Result<(), PlatformSetupRunFailure> {
        let developer_directory = self.resolved_developer_directory().await?;
        let planned = self.detect_entry(input).await;
        let device = planned.device.as_ref();
        // `xcodebuild -downloadPlatform` creates the runtime's default simulators itself (measured 12
        // devices for iOS 27.3). With one there already, a default request is done.
        if !input.is_add_device_request() && device.is_some_and(|device| device.exists) {
            LOG.debug("A simulator for the runtime exists already; nothing to create.", &[]);
            return Ok(());
        }
        let planned_model = device.and_then(|device| device.model_id.clone());
        let Some(device_type_id) = input.device_type_id.clone().or(planned_model) else {
            return Err(failed(PlatformSetupFailureClass::Unknown, "no simulator model to create"));
        };
        let planned_name = device.map(|device| device.name.clone());
        // An add-device request's planned name is already unique among the Mac's simulators.
        let name = planned_name
            .clone()
            .filter(|_| input.is_add_device_request())
            .or_else(|| input.device_name.clone())
            .or_else(|| planned_name.filter(|_| input.device_type_id.is_none()))
            .unwrap_or_else(|| default_device_name(&device_type_id));
        let build = planned.system.as_ref().and_then(|system| system.build.as_deref());
        let runtime_id = self.runtime_identifier(build, &developer_directory).await;
        let invocation = XcodeToolInvocation {
            executable: "xcrun".to_owned(),
            arguments: create_arguments(&name, &device_type_id, runtime_id.as_deref()),
            developer_directory,
        };
        let output = self.parts.runner.run(invocation, CREATE_TIMEOUT).await.map_err(|error| {
            LOG.debug("simctl create did not run", &[("error", LogValue::error(&error))]);
            failed(PlatformSetupFailureClass::Tool, "simctl create did not run")
        })?;
        if output.succeeded() {
            return Ok(());
        }
        let code = output.exit_code.map_or_else(|| "by signal".to_owned(), |code| code.to_string());
        LOG.debug(
            "simctl create failed",
            &[("exit", LogValue::private(code)), ("error", LogValue::private(suffix(&output.standard_error, 300)))],
        );
        Err(failed(
            classify_download_failure(output.exit_code, &output.standard_error, false),
            suffix(&output.standard_error, FAILURE_DETAIL_LIMIT),
        ))
    }

    async fn runtime_identifier(&self, build: Option<&str>, developer_directory: &str) -> Option<String> {
        let build = build?;
        let list: RuntimeList = self.probe(&["simctl", "list", "-j", "runtimes"], developer_directory).await?;
        list.runtimes
            .into_iter()
            .find(|runtime| runtime.buildversion.as_deref() == Some(build) && runtime.is_usable())?
            .identifier
    }

    async fn resolved_developer_directory(&self) -> Result<String, PlatformSetupRunFailure> {
        let unusable = || failed(PlatformSetupFailureClass::Tool, "no usable Xcode toolchain");
        match self.resolve_toolchain().await {
            Some(Ok(resolved)) => Ok(resolved.developer_directory.display().to_string()),
            Some(Err(error)) => {
                LOG.debug(
                    "Setup step cannot run without a toolchain",
                    &[("reason", LogValue::private(error.reason()))],
                );
                Err(unusable())
            }
            None => Err(unusable()),
        }
    }
}
