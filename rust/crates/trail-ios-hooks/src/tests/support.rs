//! Fakes shared by the tests of this crate.

use std::collections::{BTreeMap, HashSet, VecDeque};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::Notify;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_ios_toolchain::{
    SimulatorCommand, SimulatorCommandExecuting, SimulatorCommandResult, SimulatorCommandTermination,
    SimulatorRunningCommand,
};
use trail_runtime::{SessionClientKind, SessionOwnerRequest};
use trail_session::testing::FakeSessionAdapter;
use trail_session::{DeviceSessionAccess, RuntimeCoordinator, RuntimeCoordinatorConfiguration, SessionHandle};
use trail_tools::ToolSessionContext;

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

pub(crate) fn result(code: i32, output: &str) -> SimulatorCommandResult {
    SimulatorCommandResult {
        termination: SimulatorCommandTermination::Exited(code),
        standard_output: output.to_owned(),
        standard_error: if code == 0 { String::new() } else { "private native failure".to_owned() },
    }
}

pub(crate) struct FinishedCommand;

#[async_trait]
impl SimulatorRunningCommand for FinishedCommand {
    async fn wait(&self) -> TrailResult<SimulatorCommandResult> {
        Ok(result(0, ""))
    }

    async fn terminate(&self) -> Option<SimulatorCommandResult> {
        None
    }
}

#[derive(Default)]
struct Launchd {
    environment: BTreeMap<String, String>,
    live: HashSet<i64>,
    failure_variable: Option<String>,
}

/// A Simulator's launchd environment behind `simctl spawn … launchctl`.
#[derive(Default)]
pub(crate) struct StatefulExecutor(Mutex<Launchd>);

impl StatefulExecutor {
    pub(crate) fn with_live(processes: &[i64]) -> Arc<Self> {
        let executor = Self::default();
        lock(&executor.0).live = processes.iter().copied().collect();
        Arc::new(executor)
    }

    pub(crate) fn environment(&self) -> BTreeMap<String, String> {
        lock(&self.0).environment.clone()
    }

    pub(crate) fn variable(&self, name: &str) -> Option<String> {
        lock(&self.0).environment.get(name).cloned()
    }

    pub(crate) fn is_live(&self, process_id: i64) -> bool {
        lock(&self.0).live.contains(&process_id)
    }

    pub(crate) fn fail_next_mutation_of(&self, variable: &str) {
        lock(&self.0).failure_variable = Some(variable.to_owned());
    }
}

#[async_trait]
impl SimulatorCommandExecuting for StatefulExecutor {
    async fn run(&self, command: SimulatorCommand, _timeout: Duration) -> TrailResult<SimulatorCommandResult> {
        let mut state = lock(&self.0);
        let arguments: Vec<&str> = command.arguments.iter().map(String::as_str).collect();
        let Some(at) = arguments.iter().position(|argument| *argument == "launchctl") else {
            return Ok(result(0, ""));
        };
        let (Some(operation), Some(variable)) = (arguments.get(at + 1), arguments.get(at + 2)) else {
            return Ok(result(0, ""));
        };
        Ok(match *operation {
            "getenv" => result(0, state.environment.get(*variable).map_or("", String::as_str)),
            "setenv" | "unsetenv" if state.failure_variable.as_deref() == Some(*variable) => {
                state.failure_variable = None;
                result(17, "")
            }
            "setenv" => match arguments.get(at + 3) {
                Some(value) => {
                    state.environment.insert((*variable).to_owned(), (*value).to_owned());
                    result(0, "")
                }
                None => result(2, ""),
            },
            "unsetenv" => {
                state.environment.remove(*variable);
                result(0, "")
            }
            _ => result(2, ""),
        })
    }

    fn start(&self, _command: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand> {
        Arc::new(FinishedCommand)
    }
}

pub(crate) enum Outcome {
    Success(String),
    Exit(i32),
    SuspendUntilCancelled,
}

pub(crate) fn success(output: &str) -> Outcome {
    Outcome::Success(output.to_owned())
}

/// Answers commands in order and records them.
#[derive(Default)]
pub(crate) struct ScriptedExecutor {
    outcomes: Mutex<VecDeque<Outcome>>,
    invocations: Mutex<Vec<(SimulatorCommand, Duration)>>,
    pub(crate) suspended: Notify,
}

impl ScriptedExecutor {
    pub(crate) fn new(outcomes: impl IntoIterator<Item = Outcome>) -> Arc<Self> {
        Arc::new(Self { outcomes: Mutex::new(outcomes.into_iter().collect()), ..Self::default() })
    }

    pub(crate) fn invocations(&self) -> Vec<(SimulatorCommand, Duration)> {
        lock(&self.invocations).clone()
    }

    pub(crate) fn commands(&self) -> Vec<SimulatorCommand> {
        self.invocations().into_iter().map(|(command, _)| command).collect()
    }
}

#[async_trait]
impl SimulatorCommandExecuting for ScriptedExecutor {
    async fn run(&self, command: SimulatorCommand, timeout: Duration) -> TrailResult<SimulatorCommandResult> {
        lock(&self.invocations).push((command, timeout));
        let outcome = lock(&self.outcomes).pop_front();
        match outcome {
            Some(Outcome::Success(output)) => Ok(result(0, &output)),
            Some(Outcome::Exit(code)) => Ok(result(code, "")),
            Some(Outcome::SuspendUntilCancelled) => {
                self.suspended.notify_one();
                std::future::pending().await
            }
            None => Err(TrailError::new(TrailErrorCode::Internal, "The test executor ran out of outcomes.")),
        }
    }

    fn start(&self, _command: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand> {
        Arc::new(FinishedCommand)
    }
}

/// An open Session on a fake device.
pub(crate) struct Session {
    _runtime: Arc<RuntimeCoordinator>,
    handle: SessionHandle,
    pub(crate) device_id: DeviceId,
}

impl Session {
    pub(crate) async fn open(namespace: DeviceNamespace, native_identifier: &str) -> Self {
        let device_id = DeviceId::new(namespace, native_identifier).unwrap();
        let mut init = DeviceDescriptorInit::new(
            device_id.clone(),
            "Example Device",
            "test-runtime",
            DeviceObservedState::Started,
            1,
        );
        init.boot_identity = Some(format!("boot-{native_identifier}"));
        let device = DeviceDescriptor::new(init).unwrap();
        let adapter = FakeSessionAdapter::with_fixtures(namespace.as_str(), namespace, vec![device], None, None, None);
        let runtime =
            RuntimeCoordinator::new(RuntimeCoordinatorConfiguration::new("daemon-test", vec![Arc::new(adapter)]))
                .unwrap();
        let owner = SessionOwnerRequest::new(SessionClientKind::Test, "tests", "tools", "correlation", None).unwrap();
        let handle = runtime.open_session(&device_id, &owner).await.unwrap();
        Self { _runtime: runtime, handle, device_id }
    }

    pub(crate) fn context(&self) -> ToolSessionContext {
        ToolSessionContext::new(self.handle.access())
    }

    pub(crate) fn access(&self) -> &DeviceSessionAccess {
        self.handle.access()
    }
}
