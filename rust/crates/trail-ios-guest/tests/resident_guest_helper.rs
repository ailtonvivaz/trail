//! The resident guest helper: one process answers many requests, a dead one is started again, a
//! silent one is ended so a late answer never pairs with the next request.
#![cfg(target_os = "macos")]

use std::collections::VecDeque;
use std::os::unix::fs::PermissionsExt as _;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use tempfile::TempDir;
use tokio::sync::mpsc;
use trail_base::{EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_ios_guest::{
    IosSimulatorGuestHelper, IosSimulatorGuestHelperRecipe, IosSimulatorResidentGuestHelper,
    IosSimulatorResidentGuestHelperOptions, IosSimulatorResidentLaunch, IosSimulatorResidentProcess,
    IosSimulatorResidentProcessLaunching, ResidentEventLines, SubprocessResidentProcessLauncher, is_ready_line,
};
use trail_ios_toolchain::{IosSimulatorConfiguration, SimulatorCommand, SubprocessCommandExecutor};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Behaviour {
    Echo,
    Silent,
    DieAfterReady,
}

/// A tool that answers each line with `{"ok":true,"echo":<line>}`, or stays silent / dies.
struct FakeProcess {
    behaviour: Behaviour,
    sender: Mutex<Option<mpsc::UnboundedSender<String>>>,
    lines: tokio::sync::Mutex<mpsc::UnboundedReceiver<String>>,
    events: ResidentEventLines,
    terminated: AtomicBool,
}

impl FakeProcess {
    fn new(behaviour: Behaviour) -> Self {
        let (sender, lines) = mpsc::unbounded_channel();
        sender.send(r#"{"ok":true,"ready":true}"#.to_owned()).unwrap();
        Self {
            behaviour,
            sender: Mutex::new((behaviour != Behaviour::DieAfterReady).then_some(sender)),
            lines: tokio::sync::Mutex::new(lines),
            events: ResidentEventLines::default(),
            terminated: AtomicBool::new(false),
        }
    }
}

#[async_trait]
impl IosSimulatorResidentProcess for FakeProcess {
    async fn write(&self, line: &str) -> TrailResult<()> {
        if self.terminated.load(Ordering::SeqCst) {
            return Err(TrailError::new(TrailErrorCode::HostTransportUnavailable, "gone"));
        }
        if self.behaviour == Behaviour::Echo
            && let Some(sender) = self.sender.lock().unwrap().as_ref()
        {
            sender.send(format!(r#"{{"ok":true,"echo":"{line}"}}"#)).unwrap();
        }
        Ok(())
    }

    async fn next_line(&self) -> TrailResult<Option<String>> {
        Ok(self.lines.lock().await.recv().await)
    }

    fn events(&self) -> EventStream<String> {
        self.events.stream()
    }

    async fn terminate(&self) {
        self.terminated.store(true, Ordering::SeqCst);
        self.sender.lock().unwrap().take();
        self.events.finish();
    }
}

#[derive(Default)]
struct FakeLauncher {
    script: Mutex<VecDeque<Behaviour>>,
    launched: Mutex<Vec<Arc<FakeProcess>>>,
    commands: Mutex<Vec<SimulatorCommand>>,
}

#[async_trait]
impl IosSimulatorResidentProcessLaunching for FakeLauncher {
    async fn launch(&self, command: SimulatorCommand) -> TrailResult<Arc<dyn IosSimulatorResidentProcess>> {
        self.commands.lock().unwrap().push(command);
        let behaviour = self.script.lock().unwrap().pop_front().unwrap_or(Behaviour::Echo);
        let process = Arc::new(FakeProcess::new(behaviour));
        self.launched.lock().unwrap().push(process.clone());
        Ok(process)
    }
}

fn launcher(script: &[Behaviour]) -> Arc<FakeLauncher> {
    Arc::new(FakeLauncher { script: Mutex::new(script.iter().copied().collect()), ..Default::default() })
}

/// A helper whose build is already in the data directory, so no compiler runs.
fn helper(launcher: Arc<FakeLauncher>, request_timeout: Duration) -> (TempDir, IosSimulatorResidentGuestHelper) {
    let data = TempDir::new().unwrap();
    let recipe = IosSimulatorGuestHelperRecipe {
        name: "fake-tool",
        source: None,
        version: "t1",
        frameworks: &[],
        entitlements: &[],
        deployment_target: IosSimulatorGuestHelperRecipe::DEFAULT_DEPLOYMENT_TARGET,
    };
    let built = data.path().join("helpers/fake-tool-t1");
    std::fs::create_dir_all(&built).unwrap();
    let executable = built.join("fake-tool");
    std::fs::write(&executable, b"").unwrap();
    std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o755)).unwrap();
    let configuration = IosSimulatorConfiguration::new(data.path());
    let mut options = IosSimulatorResidentGuestHelperOptions::new("/usr/bin/xcrun");
    options.launcher = launcher;
    options.ready_timeout = Duration::from_secs(5);
    options.request_timeout = request_timeout;
    let resident = IosSimulatorResidentGuestHelper::new(
        IosSimulatorGuestHelper::new(recipe, configuration, Arc::new(SubprocessCommandExecutor)),
        IosSimulatorResidentLaunch { device_udid: "SIM-1".to_owned(), arguments: Vec::new() },
        options,
    );
    (data, resident)
}

const PATIENT: Duration = Duration::from_secs(5);

#[tokio::test]
async fn one_process_answers_every_request_in_order() {
    let launcher = launcher(&[Behaviour::Echo]);
    let (_data, helper) = helper(launcher.clone(), PATIENT);
    for index in 0..100 {
        let answer = helper.request(&format!("r{index}"), None).await.unwrap();
        assert_eq!(answer, format!(r#"{{"ok":true,"echo":"r{index}"}}"#));
    }
    assert_eq!(helper.launch_count(), 1);
    let commands = launcher.commands.lock().unwrap();
    assert_eq!(commands[0].arguments[..3], ["simctl", "spawn", "SIM-1"]);
}

#[tokio::test]
async fn a_process_that_ended_is_started_again_on_the_next_request() {
    let (_data, helper) = helper(launcher(&[Behaviour::DieAfterReady, Behaviour::Echo]), PATIENT);
    helper.request("lost", None).await.unwrap_err();
    assert_eq!(helper.request("again", None).await.unwrap(), r#"{"ok":true,"echo":"again"}"#);
    assert_eq!(helper.launch_count(), 2);
}

#[tokio::test]
async fn a_silent_process_times_out_as_an_unknown_outcome_and_is_ended() {
    let launcher = launcher(&[Behaviour::Silent, Behaviour::Echo]);
    let (_data, helper) = helper(launcher.clone(), Duration::from_millis(50));
    let error = helper.request("press", None).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
    assert!(launcher.launched.lock().unwrap()[0].terminated.load(Ordering::SeqCst));
    assert_eq!(helper.request("next", None).await.unwrap(), r#"{"ok":true,"echo":"next"}"#);
}

#[tokio::test]
async fn closed_for_good_starts_no_process() {
    let (_data, helper) = helper(launcher(&[Behaviour::Echo]), PATIENT);
    helper.request("one", None).await.unwrap();
    helper.close().await;
    helper.request("two", None).await.unwrap_err();
    assert_eq!(helper.launch_count(), 1);
}

#[test]
fn the_ready_line_is_a_json_object_with_ready_true() {
    assert!(is_ready_line(r#"{"ok":true,"ready":true}"#));
    assert!(!is_ready_line(r#"{"ok":true}"#));
    assert!(!is_ready_line("ready"));
}

#[test]
fn an_event_line_is_told_apart_from_an_answer() {
    assert!(ResidentEventLines::is_event(r#"{"event":"speech"}"#));
    assert!(!ResidentEventLines::is_event(r#"{"ok":true,"entries":[],"next":0}"#));
    assert!(!ResidentEventLines::is_event(r#"{"ok":true,"text":"the \"event\" word"}"#));
    assert!(!ResidentEventLines::is_event("not json"));
}

#[tokio::test]
async fn events_reach_every_listener_of_the_process_and_end_with_it() {
    let launcher = launcher(&[Behaviour::Echo]);
    let (_data, resident) = helper(launcher.clone(), PATIENT);
    let mut events = resident.events().await.unwrap();
    let process = launcher.launched.lock().unwrap()[0].clone();
    process.events.publish(r#"{"event":"speech"}"#);
    assert_eq!(events.next().await.as_deref(), Some(r#"{"event":"speech"}"#));
    resident.restart().await;
    assert_eq!(events.next().await, None);
}

#[tokio::test]
async fn the_child_process_answers_lines_and_ends_when_nobody_holds_it() {
    let script =
        r#"echo '{"ok":true,"ready":true}'; read line; echo '{"event":"speech"}'; echo "got $line"; read line"#;
    let command = SimulatorCommand::new("/bin/sh", ["-c", script]);
    let process = SubprocessResidentProcessLauncher.launch(command).await.unwrap();
    assert_eq!(process.next_line().await.unwrap().as_deref(), Some(r#"{"ok":true,"ready":true}"#));
    let mut events = process.events();
    process.write("one").await.unwrap();
    assert_eq!(process.next_line().await.unwrap().as_deref(), Some("got one"));
    assert_eq!(events.next().await.as_deref(), Some(r#"{"event":"speech"}"#));
    process.terminate().await;
    assert_eq!(process.next_line().await.unwrap(), None);
    process.write("two").await.unwrap_err();
}
