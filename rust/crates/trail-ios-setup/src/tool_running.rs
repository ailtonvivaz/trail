//! One finite run of an Xcode tool (`xcrun simctl …`, `xcodebuild …`) under a developer directory.

use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_ios_toolchain::{
    SharedCommandExecutor, SimulatorCommand, SimulatorCommandTermination, SubprocessCommandExecutor,
};

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct XcodeToolInvocation {
    pub executable: String,
    pub arguments: Vec<String>,
    /// `DEVELOPER_DIR` for the child: the same Xcode the rest of Trail drives.
    pub developer_directory: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct XcodeToolOutput {
    /// `None` when the process ended by a signal.
    pub exit_code: Option<i32>,
    pub standard_output: String,
    pub standard_error: String,
}

impl XcodeToolOutput {
    pub fn succeeded(&self) -> bool {
        self.exit_code == Some(0)
    }
}

/// What the setup provider runs Xcode tools through; tests inject a fake.
#[async_trait]
pub trait XcodeToolRunning: Send + Sync {
    async fn run(&self, invocation: XcodeToolInvocation, timeout: Duration) -> TrailResult<XcodeToolOutput>;
}

/// Production runner on top of the simulator command executor.
pub struct SimulatorXcodeToolRunner {
    executor: SharedCommandExecutor,
}

impl SimulatorXcodeToolRunner {
    pub fn new(executor: SharedCommandExecutor) -> Self {
        Self { executor }
    }
}

impl Default for SimulatorXcodeToolRunner {
    fn default() -> Self {
        Self::new(Arc::new(SubprocessCommandExecutor))
    }
}

#[async_trait]
impl XcodeToolRunning for SimulatorXcodeToolRunner {
    async fn run(&self, invocation: XcodeToolInvocation, timeout: Duration) -> TrailResult<XcodeToolOutput> {
        let environment = BTreeMap::from([("DEVELOPER_DIR".to_owned(), invocation.developer_directory)]);
        let command = SimulatorCommand::new(invocation.executable, invocation.arguments).environment(environment);
        let result = self.executor.run(command, timeout.max(Duration::from_secs(1))).await?;
        let exit_code = match result.termination {
            SimulatorCommandTermination::Exited(code) => Some(code),
            SimulatorCommandTermination::Signaled(_) => None,
        };
        Ok(XcodeToolOutput {
            exit_code,
            standard_output: result.standard_output,
            standard_error: result.standard_error,
        })
    }
}
