#![cfg(target_os = "macos")]

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{OnDrop, TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::{
    SimulatorCommand, SimulatorCommandExecuting, SimulatorCommandResult, SimulatorCommandTermination,
    SimulatorGuestProgram, SimulatorGuestProgramExecutor, SimulatorGuestProgramFailure, SimulatorGuestProgramRunning,
    SimulatorRunningCommand,
};

const TIMEOUT: Duration = Duration::from_secs(30);

fn strings(values: &[&str]) -> Vec<String> {
    values.iter().map(|value| (*value).to_owned()).collect()
}

fn result(exit: i32, standard_output: &str, standard_error: &str) -> SimulatorCommandResult {
    SimulatorCommandResult {
        termination: SimulatorCommandTermination::Exited(exit),
        standard_output: standard_output.to_owned(),
        standard_error: standard_error.to_owned(),
    }
}

fn program() -> SimulatorGuestProgram {
    SimulatorGuestProgram {
        udid: "SIM-A".to_owned(),
        name: "launchctl".to_owned(),
        arguments: strings(&["enable", "system/com.example.service"]),
    }
}

fn command() -> SimulatorCommand {
    SimulatorCommand::in_guest("/usr/bin/xcrun", program())
}

/// What `simctl` was asked and the time it was given; it answers every line the same way.
#[derive(Default)]
struct Simctl {
    lines: Mutex<Vec<Vec<String>>>,
    timeouts: Mutex<Vec<Duration>>,
}

#[async_trait]
impl SimulatorCommandExecuting for Simctl {
    async fn run(&self, command: SimulatorCommand, timeout: Duration) -> TrailResult<SimulatorCommandResult> {
        self.lines.lock().unwrap().push(command.arguments);
        self.timeouts.lock().unwrap().push(timeout);
        Ok(result(0, "by simctl", ""))
    }

    fn start(&self, _: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand> {
        panic!("nothing stays up here")
    }
}

type Answer = fn() -> Result<SimulatorCommandResult, SimulatorGuestProgramFailure>;

struct Guest {
    answer: Answer,
    programs: Mutex<Vec<SimulatorGuestProgram>>,
}

#[async_trait]
impl SimulatorGuestProgramRunning for Guest {
    async fn run(
        &self,
        program: &SimulatorGuestProgram,
        _: usize,
    ) -> Result<SimulatorCommandResult, SimulatorGuestProgramFailure> {
        self.programs.lock().unwrap().push(program.clone());
        (self.answer)()
    }
}

struct World {
    guest: Arc<Guest>,
    simctl: Arc<Simctl>,
    executor: SimulatorGuestProgramExecutor,
}

fn world(answer: Answer) -> World {
    let guest = Arc::new(Guest { answer, programs: Mutex::default() });
    let simctl = Arc::new(Simctl::default());
    World { executor: SimulatorGuestProgramExecutor::new(guest.clone(), simctl.clone()), guest, simctl }
}

impl World {
    fn simctl_lines(&self) -> Vec<Vec<String>> {
        self.simctl.lines.lock().unwrap().clone()
    }
}

#[tokio::test]
async fn a_program_core_simulator_ran_does_not_start_simctl() {
    let world = world(|| Ok(result(0, "direct", "")));

    let answer = world.executor.run(command(), TIMEOUT).await.unwrap();

    assert_eq!(answer, result(0, "direct", ""));
    assert_eq!(*world.guest.programs.lock().unwrap(), vec![program()]);
    assert!(world.simctl_lines().is_empty());
}

#[tokio::test]
async fn a_program_that_fails_is_an_answer() {
    let world = world(|| Ok(result(3, "", "Could not find service")));

    let answer = world.executor.run(command(), TIMEOUT).await.unwrap();

    assert_eq!(answer, result(3, "", "Could not find service"));
    assert!(world.simctl_lines().is_empty());
}

#[tokio::test]
async fn simctl_runs_a_program_that_did_not_start() {
    let world = world(|| {
        Err(SimulatorGuestProgramFailure::NotStarted(TrailError::new(TrailErrorCode::CapabilityUnavailable, "No.")))
    });

    let answer = world.executor.run(command(), TIMEOUT).await.unwrap();

    assert_eq!(answer, result(0, "by simctl", ""));
    let line = ["simctl", "spawn", "SIM-A", "launchctl", "enable", "system/com.example.service"];
    assert_eq!(world.simctl_lines(), vec![strings(&line)]);
}

#[tokio::test(start_paused = true)]
async fn simctl_gets_what_is_left_of_the_deadline() {
    struct Slow;

    #[async_trait]
    impl SimulatorGuestProgramRunning for Slow {
        async fn run(
            &self,
            _: &SimulatorGuestProgram,
            _: usize,
        ) -> Result<SimulatorCommandResult, SimulatorGuestProgramFailure> {
            tokio::time::advance(Duration::from_secs(20)).await;
            Err(SimulatorGuestProgramFailure::NotStarted(TrailError::new(TrailErrorCode::DeviceNotReady, "No.")))
        }
    }

    let simctl = Arc::new(Simctl::default());
    SimulatorGuestProgramExecutor::new(Arc::new(Slow), simctl.clone()).run(command(), TIMEOUT).await.unwrap();

    assert_eq!(*simctl.timeouts.lock().unwrap(), [Duration::from_secs(10)]);
}

#[tokio::test]
async fn a_program_that_may_have_run_is_not_run_again() {
    let world =
        world(|| Err(SimulatorGuestProgramFailure::Lost(TrailError::new(TrailErrorCode::DeviceNotReady, "Gone."))));

    let error = world.executor.run(command(), TIMEOUT).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    assert!(world.simctl_lines().is_empty());
}

#[tokio::test]
async fn any_other_command_is_a_subprocess() {
    let world = world(|| panic!("not a program of a simulator"));
    let command = SimulatorCommand::new("/usr/bin/xcrun", ["simctl", "list", "devices"]);

    world.executor.run(command, TIMEOUT).await.unwrap();

    assert_eq!(world.simctl_lines(), vec![strings(&["simctl", "list", "devices"])]);
}

#[tokio::test]
async fn a_program_with_input_or_an_environment_runs_through_simctl() {
    let world = world(|| panic!("CoreSimulator would not get them"));
    let mut with_input = command();
    with_input.standard_input = Some(b"input".to_vec());
    let with_environment = command().environment([("NAME".to_owned(), "value".to_owned())].into());

    for command in [with_input, with_environment] {
        assert_eq!(world.executor.run(command, TIMEOUT).await.unwrap(), result(0, "by simctl", ""));
    }
}

#[tokio::test]
async fn the_deadline_ends_the_program() {
    struct Endless(Arc<AtomicBool>);

    #[async_trait]
    impl SimulatorGuestProgramRunning for Endless {
        async fn run(
            &self,
            _: &SimulatorGuestProgram,
            _: usize,
        ) -> Result<SimulatorCommandResult, SimulatorGuestProgramFailure> {
            let _ended = OnDrop::new(|| self.0.store(true, Ordering::SeqCst));
            std::future::pending().await
        }
    }

    let (ended, simctl) = (Arc::new(AtomicBool::new(false)), Arc::new(Simctl::default()));
    let executor = SimulatorGuestProgramExecutor::new(Arc::new(Endless(ended.clone())), simctl.clone());

    let error = executor.run(command(), Duration::from_millis(1)).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert!(ended.load(Ordering::SeqCst));
    assert!(simctl.lines.lock().unwrap().is_empty());
}
