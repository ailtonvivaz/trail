use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::watch;
use trail_base::{Buffering, EventSender, TrailResult, event_stream};
use trail_device::{
    PlatformSetupFailureClass, PlatformSetupPhase, PlatformSetupProgress, PlatformSetupProgressSink,
    PlatformSetupProvider, PlatformSetupRunError, PlatformSetupRunFailure, PlatformSetupRunInput,
    PlatformSetupStepKind,
};
use trail_ios_toolchain::IosSimulatorToolchainError;

use super::support::{self, DEVELOPER_DIRECTORY};
use crate::process_launching::{
    LaunchedSetupProcess, SetupProcessChunk, SetupProcessExit, SetupProcessHandle, SetupProcessLaunchError,
    SetupProcessLaunching, SetupProcessSpec, SetupProcessStream,
};
use crate::provider::{IosPlatformSetupProvider, ToolchainResolution};
use crate::setup_run::{SetupCancellationTimings, SetupLineSplitter, create_arguments, default_device_name};
use crate::tool_running::{XcodeToolInvocation, XcodeToolOutput, XcodeToolRunning};

#[derive(Clone, Copy)]
enum Ending {
    /// Exits by itself after its scripted output.
    Exits(i32),
    /// Runs until it receives this signal.
    DiesOnSignal(i32),
}

struct FakeProcess {
    signals: Mutex<Vec<i32>>,
    ending: Ending,
    exit: watch::Sender<Option<SetupProcessExit>>,
    /// Held while the process lives: dropping it ends the output stream.
    output: Mutex<Option<EventSender<SetupProcessChunk>>>,
}

impl FakeProcess {
    fn finish(&self, exit: SetupProcessExit) {
        self.exit.send_replace(Some(exit));
        self.output.lock().unwrap().take();
    }
}

#[async_trait]
impl SetupProcessHandle for FakeProcess {
    fn signal_group(&self, signal: i32) {
        // Signals received while alive, like the real handle.
        if self.exit.borrow().is_some() {
            return;
        }
        self.signals.lock().unwrap().push(signal);
        if matches!(self.ending, Ending::DiesOnSignal(target) if target == signal) {
            self.finish(SetupProcessExit::Signaled(signal));
        }
    }

    async fn wait_for_exit(&self) -> SetupProcessExit {
        let mut exit = self.exit.subscribe();
        exit.wait_for(Option::is_some).await.unwrap().unwrap()
    }
}

struct FakeLauncher {
    chunks: Vec<SetupProcessChunk>,
    ending: Ending,
    failure: Option<SetupProcessLaunchError>,
    launched: Mutex<Vec<(SetupProcessSpec, Arc<FakeProcess>)>>,
}

impl FakeLauncher {
    fn new(chunks: Vec<SetupProcessChunk>, ending: Ending) -> Arc<Self> {
        Arc::new(Self { chunks, ending, failure: None, launched: Mutex::default() })
    }

    fn spec(&self) -> Option<SetupProcessSpec> {
        self.launched.lock().unwrap().first().map(|launched| launched.0.clone())
    }

    fn signals(&self) -> Vec<i32> {
        self.launched.lock().unwrap()[0].1.signals.lock().unwrap().clone()
    }

    fn launches(&self) -> usize {
        self.launched.lock().unwrap().len()
    }
}

impl SetupProcessLaunching for FakeLauncher {
    fn launch(&self, spec: &SetupProcessSpec) -> Result<LaunchedSetupProcess, SetupProcessLaunchError> {
        if let Some(failure) = &self.failure {
            return Err(failure.clone());
        }
        let (sender, output) = event_stream(Buffering::Unbounded);
        for chunk in &self.chunks {
            sender.send(chunk.clone());
        }
        let process = Arc::new(FakeProcess {
            signals: Mutex::default(),
            ending: self.ending,
            exit: watch::Sender::new(None),
            output: Mutex::new(Some(sender)),
        });
        if let Ending::Exits(code) = self.ending {
            process.finish(SetupProcessExit::Exited(code));
        }
        self.launched.lock().unwrap().push((spec.clone(), process.clone()));
        Ok(LaunchedSetupProcess { handle: process, output })
    }
}

type Handler = Box<dyn Fn(&XcodeToolInvocation) -> XcodeToolOutput + Send + Sync>;

struct FakeToolRunner {
    handler: Handler,
    invocations: Mutex<Vec<XcodeToolInvocation>>,
}

#[async_trait]
impl XcodeToolRunning for FakeToolRunner {
    async fn run(&self, invocation: XcodeToolInvocation, _: Duration) -> TrailResult<XcodeToolOutput> {
        self.invocations.lock().unwrap().push(invocation.clone());
        Ok((self.handler)(&invocation))
    }
}

fn output(exit: i32, stdout: &str, stderr: &str) -> XcodeToolOutput {
    XcodeToolOutput { exit_code: Some(exit), standard_output: stdout.to_owned(), standard_error: stderr.to_owned() }
}

fn runner(handler: impl Fn(&XcodeToolInvocation) -> XcodeToolOutput + Send + Sync + 'static) -> Arc<FakeToolRunner> {
    Arc::new(FakeToolRunner { handler: Box::new(handler), invocations: Mutex::default() })
}

struct Subject {
    provider: IosPlatformSetupProvider,
    _cache: tempfile::TempDir,
}

fn subject(launcher: Arc<FakeLauncher>, runner: Arc<FakeToolRunner>, resolution: ToolchainResolution) -> Subject {
    let (mut parts, cache) = support::parts(resolution, "", 100_000_000_000);
    parts.runner = runner;
    parts.launcher = launcher;
    parts.cancellation = SetupCancellationTimings {
        interrupt_to_terminate: Duration::from_millis(30),
        terminate_to_kill: Duration::from_millis(30),
    };
    Subject { provider: IosPlatformSetupProvider::new(parts), _cache: cache }
}

fn launching(launcher: Arc<FakeLauncher>) -> Subject {
    subject(launcher, runner(|_| output(1, "", "no fake")), Ok(support::toolchain()))
}

fn quiet() -> PlatformSetupProgressSink {
    Arc::new(|_| {})
}

fn recording() -> (PlatformSetupProgressSink, Arc<Mutex<Vec<PlatformSetupProgress>>>) {
    let log = Arc::new(Mutex::new(Vec::new()));
    let recorded = log.clone();
    (Arc::new(move |progress| recorded.lock().unwrap().push(progress)), log)
}

fn chunk(text: &str, stream: SetupProcessStream) -> SetupProcessChunk {
    SetupProcessChunk { stream, data: text.as_bytes().to_vec() }
}

fn out(text: &str) -> SetupProcessChunk {
    chunk(text, SetupProcessStream::StandardOutput)
}

fn err(text: &str) -> SetupProcessChunk {
    chunk(text, SetupProcessStream::StandardError)
}

async fn run(
    subject: &Subject,
    step: PlatformSetupStepKind,
    input: PlatformSetupRunInput,
) -> Option<PlatformSetupRunError> {
    match subject.provider.run(step, input, quiet()).await {
        Ok(()) => None,
        Err(PlatformSetupRunFailure::Step(error)) => Some(error),
        Err(error) => panic!("unexpected error: {error}"),
    }
}

async fn download(subject: &Subject) -> Option<PlatformSetupRunError> {
    run(subject, PlatformSetupStepKind::Download, PlatformSetupRunInput::default()).await
}

fn class(error: Option<PlatformSetupRunError>) -> Option<PlatformSetupFailureClass> {
    error.map(|error| error.failure_class())
}

#[tokio::test]
async fn download_spawns_xcodebuild_and_maps_its_progress() {
    let line = "Downloading iOS 27.2 Simulator (24B114) (arm64): ";
    let launcher = FakeLauncher::new(
        vec![
            out("Finding content...\n"),
            out(&format!("{line}12.3% (1.02 GB of 8.32 GB)\r")),
            out(&format!("{line}50.0% (4.16 GB of 8.32 GB)\r")),
            out(&format!("{line}99.0% (8.2")),
            out("4 GB of 8.32 GB)\r\n"),
        ],
        Ending::Exits(0),
    );
    let subject = launching(launcher.clone());
    let (progress, log) = recording();
    let input = PlatformSetupRunInput { build: Some("24B114".to_owned()), ..Default::default() };
    subject.provider.run(PlatformSetupStepKind::Download, input, progress).await.unwrap();

    let spec = launcher.spec().unwrap();
    assert_eq!(spec.executable, "xcodebuild");
    assert_eq!(
        spec.arguments,
        ["-downloadPlatform", "iOS", "-architectureVariant", "arm64", "-buildVersion", "24B114"]
    );
    assert_eq!(spec.environment.get("DEVELOPER_DIR").map(String::as_str), Some(DEVELOPER_DIRECTORY));
    assert_eq!(spec.environment.get("LANG").map(String::as_str), Some("en_US.UTF-8"));
    assert_eq!(spec.environment.get("LC_ALL").map(String::as_str), Some("en_US.UTF-8"));

    let log = log.lock().unwrap();
    assert_eq!(log.first().map(|progress| progress.phase), Some(PlatformSetupPhase::Preparing));
    let downloading: Vec<_> = log.iter().filter(|progress| progress.phase == PlatformSetupPhase::Downloading).collect();
    assert_eq!(downloading.len(), 3);
    assert_eq!(downloading[0].bytes_done, Some(1_020_000_000));
    assert_eq!(downloading[0].bytes_total, Some(8_320_000_000));
    assert_eq!(downloading[2].bytes_done, Some(8_240_000_000));
}

#[tokio::test]
async fn without_a_build_the_build_version_flag_is_omitted() {
    let launcher = FakeLauncher::new(Vec::new(), Ending::Exits(0));
    assert_eq!(download(&launching(launcher.clone())).await, None);
    assert_eq!(launcher.spec().unwrap().arguments, ["-downloadPlatform", "iOS", "-architectureVariant", "arm64"]);
}

#[tokio::test]
async fn a_duplicate_of_an_installed_runtime_is_success() {
    let launcher = FakeLauncher::new(vec![err("error: Duplicate of 24B114\n")], Ending::Exits(1));
    assert_eq!(download(&launching(launcher)).await, None);
}

#[tokio::test]
async fn a_non_zero_exit_is_classified_from_the_output_tail() {
    let launcher = FakeLauncher::new(vec![err("The Internet connection appears to be offline.\n")], Ending::Exits(70));
    let error = download(&launching(launcher)).await.unwrap();
    assert_eq!(error.failure_class(), PlatformSetupFailureClass::Network);
    assert!(error.detail().contains("offline"));
}

#[tokio::test]
async fn an_unknown_failure_stays_unknown_and_a_launch_failure_is_a_tool_failure() {
    let boom = FakeLauncher::new(vec![err("boom\n")], Ending::Exits(1));
    assert_eq!(class(download(&launching(boom)).await), Some(PlatformSetupFailureClass::Unknown));
    let failing = Arc::new(FakeLauncher {
        chunks: Vec::new(),
        ending: Ending::Exits(0),
        failure: Some(SetupProcessLaunchError { executable: "xcodebuild".to_owned(), errno: 2 }),
        launched: Mutex::default(),
    });
    assert_eq!(class(download(&launching(failing)).await), Some(PlatformSetupFailureClass::Tool));
}

#[tokio::test]
async fn without_a_toolchain_the_download_fails_as_tool_spawning_nothing() {
    let launcher = FakeLauncher::new(Vec::new(), Ending::Exits(0));
    let subject = subject(
        launcher.clone(),
        runner(|_| output(1, "", "no fake")),
        Err(IosSimulatorToolchainError::DeveloperDirectoryUnavailable),
    );
    assert_eq!(class(download(&subject).await), Some(PlatformSetupFailureClass::Tool));
    assert_eq!(launcher.launches(), 0);
}

#[tokio::test]
async fn the_install_step_is_a_no_op() {
    let launcher = FakeLauncher::new(Vec::new(), Ending::Exits(0));
    let subject = launching(launcher.clone());
    assert_eq!(run(&subject, PlatformSetupStepKind::Install, PlatformSetupRunInput::default()).await, None);
    assert_eq!(launcher.launches(), 0);
}

/// Drops a download once its process started, and answers the signals it got until it ended.
async fn signals_after_cancel(ending: Ending) -> Vec<i32> {
    let launcher = FakeLauncher::new(Vec::new(), ending);
    let subject = launching(launcher.clone());
    let task = tokio::spawn(async move { download(&subject).await });
    tokio::time::timeout(Duration::from_secs(2), async {
        while launcher.launches() == 0 {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
    let process = launcher.launched.lock().unwrap()[0].1.clone();
    tokio::time::timeout(Duration::from_secs(2), process.wait_for_exit()).await.unwrap();
    launcher.signals()
}

#[tokio::test]
async fn cancelling_sends_sigint_then_sigterm_then_sigkill() {
    let signals = signals_after_cancel(Ending::DiesOnSignal(libc::SIGKILL)).await;
    assert_eq!(signals, [libc::SIGINT, libc::SIGTERM, libc::SIGKILL]);
}

#[tokio::test]
async fn a_process_that_stops_on_sigint_is_not_signalled_again() {
    assert_eq!(signals_after_cancel(Ending::DiesOnSignal(libc::SIGINT)).await, [libc::SIGINT]);
}

fn creation_runner(create_exit: i32, create_error: &'static str) -> Arc<FakeToolRunner> {
    runner(move |invocation| {
        if invocation.arguments.starts_with(&["simctl".to_owned(), "create".to_owned()]) {
            return output(create_exit, "UDID", create_error);
        }
        let key = invocation.arguments.join(" ");
        let stdout = match key.as_str() {
            "simctl runtime match list -j" => {
                r#"{"iphoneos27.2":{"chosenRuntimeBuild":"24B114","defaultBuild":"24B114","platform":"com.apple.platform.iphoneos","sdkVersion":"27.2"}}"#
            }
            "simctl runtime list -j" => {
                r#"{"U1":{"build":"24B114","state":"Ready","version":"27.2","platformIdentifier":"com.apple.platform.iphonesimulator","runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-2"}}"#
            }
            "simctl list -j runtimes" => {
                r#"{"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-2","version":"27.2","buildversion":"24B114","isAvailable":true,"supportedDeviceTypes":[{"name":"iPhone 18 Pro","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","productFamily":"iPhone"}]}]}"#
            }
            "simctl list -j devices" => r#"{"devices":{}}"#,
            _ => return output(1, "", &format!("no fake for {key}")),
        };
        output(0, stdout, "")
    })
}

fn creating(runner: Arc<FakeToolRunner>) -> Subject {
    subject(FakeLauncher::new(Vec::new(), Ending::Exits(0)), runner, Ok(support::toolchain()))
}

fn create_invocation(runner: &FakeToolRunner) -> XcodeToolInvocation {
    let invocations = runner.invocations.lock().unwrap();
    let found = invocations.iter().find(|invocation| invocation.arguments.get(1).is_some_and(|a| a == "create"));
    found.unwrap().clone()
}

#[tokio::test]
async fn create_device_defaults_to_the_detected_model_and_runtime() {
    let runner = creation_runner(0, "");
    let subject = creating(runner.clone());
    let (progress, log) = recording();
    subject
        .provider
        .run(PlatformSetupStepKind::CreateDevice, PlatformSetupRunInput::default(), progress)
        .await
        .unwrap();
    assert_eq!(log.lock().unwrap().first().map(|progress| progress.phase), Some(PlatformSetupPhase::Creating));

    let create = create_invocation(&runner);
    assert_eq!(create.executable, "xcrun");
    assert_eq!(PathBuf::from(&create.developer_directory), PathBuf::from(DEVELOPER_DIRECTORY));
    assert_eq!(
        create.arguments,
        [
            "simctl",
            "create",
            "iPhone 18 Pro",
            "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
            "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
        ]
    );
    assert!(!create.arguments.iter().any(|argument| argument == "--set"));
}

#[tokio::test]
async fn an_explicit_model_and_name_override_the_defaults() {
    let runner = creation_runner(0, "");
    let input = PlatformSetupRunInput {
        device_type_id: Some("com.apple.CoreSimulator.SimDeviceType.iPhone-17".to_owned()),
        device_name: Some("Example".to_owned()),
        ..Default::default()
    };
    assert_eq!(run(&creating(runner.clone()), PlatformSetupStepKind::CreateDevice, input).await, None);
    assert_eq!(
        create_invocation(&runner).arguments[..4],
        ["simctl", "create", "Example", "com.apple.CoreSimulator.SimDeviceType.iPhone-17"]
    );
}

#[test]
fn a_model_without_a_name_is_named_after_the_model() {
    assert_eq!(default_device_name("com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"), "iPhone 17 Pro");
    assert_eq!(create_arguments("A", "T", None), ["simctl", "create", "A", "T"]);
}

#[tokio::test]
async fn a_failed_simctl_create_is_a_classified_failure() {
    let subject = creating(creation_runner(1, "No space left on device"));
    let error = run(&subject, PlatformSetupStepKind::CreateDevice, PlatformSetupRunInput::default()).await;
    assert_eq!(class(error), Some(PlatformSetupFailureClass::Disk));
}

#[test]
fn lines_split_on_carriage_returns_and_newlines_holding_a_partial_line() {
    let mut splitter = SetupLineSplitter::default();
    assert_eq!(splitter.feed(b"a\rb\r\n\nc"), ["a", "b"]);
    assert_eq!(splitter.feed(b"d\r"), ["cd"]);
    assert_eq!(splitter.flush(), None);
    assert!(splitter.feed(b"tail").is_empty());
    assert_eq!(splitter.flush(), Some("tail".to_owned()));
}
