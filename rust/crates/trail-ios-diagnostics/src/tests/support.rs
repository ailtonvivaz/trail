//! A scripted host executor and one open Session on a fake Simulator.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::Notify;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_ios_toolchain::{
    IosSimulatorConfiguration, SimulatorCommand, SimulatorCommandExecuting, SimulatorCommandResult,
    SimulatorCommandTermination, SimulatorRunningCommand,
};
use trail_runtime::{SessionClientKind, SessionOwnerRequest, SessionReadiness};
use trail_session::testing::FakeSessionAdapter;
use trail_session::{RuntimeCoordinator, RuntimeCoordinatorConfiguration, SessionHandle};
use trail_tools::ToolSessionContext;

use crate::IosSimulatorDiagnosticsProvider;

pub(super) const XCRUN: &str = "/usr/bin/xcrun-diagnostics-test";
pub(super) const UDID: &str = "IOS-DIAGNOSTICS-TEST";

pub(super) enum Outcome {
    Result(SimulatorCommandResult),
    Failure(TrailError),
    /// Never answers; the notification says the command started.
    Suspend(Arc<Notify>),
}

pub(super) fn exited(code: i32, standard_output: &str, standard_error: &str) -> Outcome {
    Outcome::Result(SimulatorCommandResult {
        termination: SimulatorCommandTermination::Exited(code),
        standard_output: standard_output.to_owned(),
        standard_error: standard_error.to_owned(),
    })
}

pub(super) fn output(text: &str) -> Outcome {
    exited(0, text, "")
}

#[derive(Default)]
pub(super) struct ScriptedExecutor {
    outcomes: Mutex<VecDeque<Outcome>>,
    commands: Mutex<Vec<SimulatorCommand>>,
}

impl ScriptedExecutor {
    pub(super) fn new(outcomes: impl IntoIterator<Item = Outcome>) -> Arc<Self> {
        Arc::new(Self { outcomes: Mutex::new(outcomes.into_iter().collect()), commands: Mutex::default() })
    }

    pub(super) fn commands(&self) -> Vec<SimulatorCommand> {
        self.commands.lock().unwrap().clone()
    }
}

#[async_trait]
impl SimulatorCommandExecuting for ScriptedExecutor {
    async fn run(&self, command: SimulatorCommand, _timeout: Duration) -> TrailResult<SimulatorCommandResult> {
        self.commands.lock().unwrap().push(command);
        let outcome = self.outcomes.lock().unwrap().pop_front();
        match outcome {
            Some(Outcome::Result(result)) => Ok(result),
            Some(Outcome::Failure(error)) => Err(error),
            Some(Outcome::Suspend(started)) => {
                started.notify_one();
                std::future::pending().await
            }
            None => Err(TrailError::new(TrailErrorCode::Internal, "The scripted executor ran out of outcomes.")),
        }
    }

    fn start(&self, _command: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand> {
        unreachable!("no diagnostics tool starts a long command through the executor")
    }
}

pub(super) fn provider(executor: Arc<ScriptedExecutor>) -> IosSimulatorDiagnosticsProvider {
    let mut configuration = IosSimulatorConfiguration::new("/private/tmp/trail-ios-diagnostics-tests");
    configuration.xcrun_path = XCRUN.to_owned();
    IosSimulatorDiagnosticsProvider::new(configuration, executor, Arc::new(FakeRuntimeClock::new(0)))
}

/// `xcrun <arguments>` with an output limit.
pub(super) fn command(arguments: &[&str], output_limit_bytes: usize) -> SimulatorCommand {
    SimulatorCommand::new(XCRUN, arguments.iter().copied()).output_limit_bytes(output_limit_bytes)
}

pub(super) struct Session {
    _runtime: Arc<RuntimeCoordinator>,
    handle: SessionHandle,
}

impl Session {
    pub(super) async fn open() -> Self {
        let device_id = DeviceId::new(DeviceNamespace::IosSimulator, UDID).unwrap();
        let mut init = DeviceDescriptorInit::new(
            device_id.clone(),
            "iOS Diagnostics Test Device",
            "test-runtime",
            DeviceObservedState::Started,
            1,
        );
        init.boot_identity = Some("boot-diagnostics-test".to_owned());
        init.session_readiness = SessionReadiness::Ready;
        let adapter = FakeSessionAdapter::new(vec![DeviceDescriptor::new(init).unwrap()]);
        let runtime = RuntimeCoordinator::new(RuntimeCoordinatorConfiguration::new(
            "ios-diagnostics-tests",
            vec![Arc::new(adapter)],
        ))
        .unwrap();
        let owner = SessionOwnerRequest::new(
            SessionClientKind::Test,
            "ios-diagnostics-tests",
            "tools.test",
            "ios-diagnostics-tests",
            None,
        )
        .unwrap();
        let handle = runtime.open_session(&device_id, &owner).await.unwrap();
        Self { _runtime: runtime, handle }
    }

    pub(super) fn context(&self) -> ToolSessionContext {
        ToolSessionContext::new(self.handle.access())
    }
}
