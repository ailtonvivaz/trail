use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_device_contracts::{
    IosDeviceHostInstallError, IosDeviceHostInstallInterruption, IosDeviceHostInstallResult, IosDeviceHostInstalling,
};
use trail_ios_toolchain::{
    SimulatorCommand, SimulatorCommandExecuting, SimulatorCommandResult, SimulatorCommandTermination,
    SimulatorRunningCommand,
};

use super::XcrunDevicectlInstaller;
use super::device_source::{DevicectlDeviceListing, IosDevicectlDeviceSource};

const UDID: &str = "00008150-001A2B3C4D5E6F70";
const APP: &str = "/tmp/ExampleApp.app";

#[derive(Clone)]
enum Step {
    Ends { status: i32, stderr: &'static str, json: Option<&'static str> },
    Fails(TrailErrorCode),
}

const DONE: Step = Step::Ends { status: 0, stderr: "", json: None };

/// Answers `xcrun --find devicectl` and the install, and writes the `--json-output` file the way
/// `devicectl` does.
struct ScriptedExecutor {
    find: Step,
    install: Step,
    runs: Mutex<Vec<(SimulatorCommand, Duration)>>,
}

impl ScriptedExecutor {
    fn new(find: Step, install: Step) -> Arc<Self> {
        Arc::new(Self { find, install, runs: Mutex::default() })
    }

    fn runs(&self) -> Vec<(SimulatorCommand, Duration)> {
        self.runs.lock().unwrap().clone()
    }

    async fn install(self: &Arc<Self>) -> Result<IosDeviceHostInstallResult, IosDeviceHostInstallError> {
        XcrunDevicectlInstaller::new(self.clone()).install(Path::new(APP), UDID).await
    }
}

fn output_path(command: &SimulatorCommand) -> Option<&String> {
    let flag = command.arguments.iter().position(|argument| argument == "--json-output")?;
    command.arguments.get(flag + 1)
}

#[async_trait]
impl SimulatorCommandExecuting for ScriptedExecutor {
    async fn run(&self, command: SimulatorCommand, timeout: Duration) -> TrailResult<SimulatorCommandResult> {
        self.runs.lock().unwrap().push((command.clone(), timeout));
        let step = if command.arguments[0] == "--find" { &self.find } else { &self.install };
        match step {
            Step::Ends { status, stderr, json } => {
                if let (Some(json), Some(path)) = (json, output_path(&command)) {
                    std::fs::write(path, json).unwrap();
                }
                Ok(SimulatorCommandResult {
                    termination: SimulatorCommandTermination::Exited(*status),
                    standard_output: String::new(),
                    standard_error: (*stderr).to_owned(),
                })
            }
            Step::Fails(code) => Err(TrailError::new(*code, "The command did not end.")),
        }
    }

    fn start(&self, _command: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand> {
        unreachable!("devicectl is never left running")
    }
}

#[tokio::test]
async fn installs_by_udid_with_the_limit_and_a_little_more_for_the_process() {
    let executor = ScriptedExecutor::new(DONE, DONE);
    assert_eq!(executor.install().await, Ok(IosDeviceHostInstallResult::Installed));

    let runs = executor.runs();
    assert_eq!(runs[0].0.arguments, ["--find", "devicectl"]);
    let (install, bound) = &runs[1];
    let output = output_path(install).unwrap();
    assert_eq!(install.executable, "/usr/bin/xcrun");
    assert_eq!(
        install.arguments,
        [
            "devicectl",
            "device",
            "install",
            "app",
            "--device",
            UDID,
            "-q",
            "--timeout",
            "300",
            APP,
            "--json-output",
            output,
        ]
    );
    assert_eq!(*bound, Duration::from_secs(315));
}

#[tokio::test]
async fn without_devicectl_nothing_is_installed() {
    let executor = ScriptedExecutor::new(Step::Ends { status: 1, stderr: "", json: None }, DONE);
    assert_eq!(executor.install().await, Ok(IosDeviceHostInstallResult::Unavailable));
    assert_eq!(executor.runs().len(), 1);
}

#[tokio::test]
async fn a_lookup_that_does_not_answer_is_not_absence() {
    let executor = ScriptedExecutor::new(Step::Fails(TrailErrorCode::Timeout), DONE);
    let Err(IosDeviceHostInstallError::Unexpected(error)) = executor.install().await else {
        panic!("expected an error");
    };
    assert_eq!((error.code, error.retryable), (TrailErrorCode::Timeout, true));
    assert_eq!(executor.runs().len(), 1);
}

#[tokio::test]
async fn a_failure_carries_what_the_command_wrote() {
    let json = r#"{"error":{"localizedDescription":"nope"}}"#;
    let executor = ScriptedExecutor::new(DONE, Step::Ends { status: 1, stderr: "boom", json: Some(json) });
    let Ok(IosDeviceHostInstallResult::Failed(failure)) = executor.install().await else {
        panic!("expected a failure");
    };
    assert_eq!(failure.standard_error, "boom");
    assert_eq!(failure.output_json.as_deref(), Some(json.as_bytes()));
}

#[tokio::test]
async fn an_install_that_started_and_was_stopped_is_an_interruption() {
    for (code, interruption) in [
        (TrailErrorCode::Timeout, IosDeviceHostInstallInterruption::TimedOut),
        (TrailErrorCode::Cancelled, IosDeviceHostInstallInterruption::Cancelled),
    ] {
        let executor = ScriptedExecutor::new(DONE, Step::Fails(code));
        assert_eq!(executor.install().await, Err(IosDeviceHostInstallError::Interrupted(interruption)));
    }
}

#[tokio::test]
async fn the_output_file_is_removed_after_success_and_failure() {
    for status in [0, 1] {
        let executor = ScriptedExecutor::new(DONE, Step::Ends { status, stderr: "", json: Some("{}") });
        executor.install().await.unwrap();
        let runs = executor.runs();
        assert!(!Path::new(output_path(&runs[1].0).unwrap()).exists());
    }
}

/// The first two carry both `properties` and the deprecated keys, as the real output does; the last
/// ones only the deprecated keys, what an older Xcode prints.
const LISTING: &str = r#"{"result":{"devices":[
  {"connectionProperties":{"pairingState":"paired"},
   "hardwareProperties":{"platform":"iOS","udid":"00008110-000000000000001E"},
   "properties":{"connection":{"pairingState":"paired"},"hardware":{"platform":"iOS","udid":"00008110-000000000000001E"}}},
  {"connectionProperties":{"pairingState":"paired"},
   "hardwareProperties":{"platform":"watchOS","udid":"00008320-000000000000003A"},
   "properties":{"connection":{"pairingState":"paired"},"hardware":{"platform":"watchOS","udid":"00008320-000000000000003A"}}},
  {"connectionProperties":{"pairingState":"unpaired"},
   "hardwareProperties":{"platform":"iOS","udid":"00008110-000000000000004E"}},
  {"connectionProperties":{"pairingState":"paired"},
   "hardwareProperties":{"platform":"iOS","udid":"00008110-000000000000005E"}},
  {"connectionProperties":{"pairingState":"paired"},"hardwareProperties":{"platform":"iOS"}}
]}}"#;

#[test]
fn only_paired_ios_devices_with_a_udid_are_listed() {
    let udids = IosDevicectlDeviceSource::paired_ios_udids(LISTING.as_bytes()).unwrap();
    assert_eq!(udids, ["00008110-000000000000001E", "00008110-000000000000005E"]);
    assert!(IosDevicectlDeviceSource::paired_ios_udids(b"{}").is_err());
}

type Listing = TrailResult<Option<Vec<u8>>>;

/// Answers each listing in turn: a document, nothing, or a failure.
struct Listings(Arc<Mutex<Vec<Listing>>>);

#[async_trait]
impl DevicectlDeviceListing for Listings {
    async fn list_devices_json(&self) -> Listing {
        self.0.lock().unwrap().remove(0)
    }
}

#[tokio::test]
async fn one_run_a_minute_whatever_the_outcome() {
    let listings = Arc::new(Mutex::new(vec![
        Ok(Some(LISTING.as_bytes().to_vec())),
        Ok(None),
        Err(TrailError::new(TrailErrorCode::Internal, "The subprocess could not be executed.")),
        Ok(Some(LISTING.as_bytes().to_vec())),
    ]));
    let now = Arc::new(Mutex::new(Instant::now()));
    let clock = now.clone();
    let source = IosDevicectlDeviceSource::with(
        Box::new(Listings(listings.clone())),
        IosDevicectlDeviceSource::DEFAULT_MINIMUM_INTERVAL,
        Box::new(move || *clock.lock().unwrap()),
    );
    for (found, left) in [(2, 3), (0, 2), (0, 1), (2, 0)] {
        assert_eq!(source.paired_udids().await.len(), found);
        *now.lock().unwrap() += Duration::from_secs(59);
        assert_eq!(source.paired_udids().await.len(), found);
        assert_eq!(listings.lock().unwrap().len(), left);
        *now.lock().unwrap() += Duration::from_secs(2);
    }
}

#[tokio::test]
async fn prepare_device_uses_the_selected_udid_and_only_the_official_image_service() {
    use trail_ios_device::IosDevicePreparing;
    let executor = ScriptedExecutor::new(DONE, DONE);
    let host = XcrunDevicectlInstaller::new(executor.clone());
    host.check_available().await.unwrap();
    host.mount(UDID).await.unwrap();
    let runs = executor.runs();
    assert_eq!(runs.len(), 2);
    assert_eq!(runs[0].0.arguments, ["--find", "devicectl"]);
    let (command, bound) = &runs[1];
    assert_eq!(command.executable, "/usr/bin/xcrun");
    let path = output_path(command).unwrap();
    assert_eq!(
        command.arguments,
        ["devicectl", "device", "info", "ddiServices", "--device", UDID, "--json-output", path]
    );
    assert_eq!(*bound, Duration::from_secs(120));
}

#[tokio::test]
async fn prepare_device_reports_missing_xcode_failure_and_timeout_without_exposing_output() {
    use trail_ios_device::IosDevicePreparing;
    let failed = Step::Ends { status: 1, stderr: "private device name", json: None };
    let executor = ScriptedExecutor::new(failed.clone(), DONE);
    let host = XcrunDevicectlInstaller::new(executor.clone());
    assert_eq!(host.check_available().await.unwrap_err().detail_value("reason"), Some("xcode_required"));
    assert_eq!(executor.runs().len(), 1);
    for (code, reason) in
        [(TrailErrorCode::Internal, "xcode_required"), (TrailErrorCode::Timeout, "ddi_prepare_timeout")]
    {
        let executor = ScriptedExecutor::new(Step::Fails(code), DONE);
        let host = XcrunDevicectlInstaller::new(executor.clone());
        assert_eq!(host.check_available().await.unwrap_err().detail_value("reason"), Some(reason));
        assert_eq!(executor.runs().len(), 1);
    }
    for (step, reason) in [(failed, "ddi_mount_failed"), (Step::Fails(TrailErrorCode::Timeout), "ddi_prepare_timeout")]
    {
        let host = XcrunDevicectlInstaller::new(ScriptedExecutor::new(DONE, step));
        let error = host.mount(UDID).await.unwrap_err();
        assert_eq!(error.detail_value("reason"), Some(reason));
        assert!(!error.message.contains("private device name"));
    }
}
