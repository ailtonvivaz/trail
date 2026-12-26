//! A scripted command executor and a Session on a fake Simulator.

use std::collections::HashMap;
use std::future::Future;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{DeviceId, DeviceNamespace, TrailResult};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_ios_toolchain::{
    IosSimulatorConfiguration, IosSimulatorGuestServices, SimulatorCommand, SimulatorCommandExecuting,
    SimulatorCommandResult, SimulatorCommandTermination, SimulatorRunningCommand,
};
use trail_location::LocationAppliedStateStore;
use trail_runtime::{
    PlatformScreenshot, ScreenGeometry, ScreenPixelSize, ScreenRect, SessionClientKind, SessionOwnerRequest,
};
use trail_session::testing::{FakeOutputFixture, FakeSessionAdapter};
use trail_session::{DeviceSessionAccess, RuntimeCoordinator, RuntimeCoordinatorConfiguration, SessionHandle};
use trail_tools::{ToolProvider, TrailToolbox};

use crate::IosSimulatorToolsProvider;

type Script = Box<dyn FnMut(&SimulatorCommand) -> TrailResult<SimulatorCommandResult> + Send>;

/// Records every command and answers it as the test scripts.
pub(super) struct ScriptedExecutor {
    commands: Mutex<Vec<SimulatorCommand>>,
    script: Mutex<Script>,
}

impl ScriptedExecutor {
    pub(super) fn new(
        script: impl FnMut(&SimulatorCommand) -> TrailResult<SimulatorCommandResult> + Send + 'static,
    ) -> Arc<Self> {
        Arc::new(Self { commands: Mutex::default(), script: Mutex::new(Box::new(script)) })
    }

    pub(super) fn silent() -> Arc<Self> {
        Self::new(|_| Ok(success("")))
    }

    pub(super) fn commands(&self) -> Vec<SimulatorCommand> {
        self.commands.lock().unwrap().clone()
    }

    pub(super) fn arguments(&self) -> Vec<Vec<String>> {
        self.commands().into_iter().map(|command| command.arguments).collect()
    }
}

#[async_trait]
impl SimulatorCommandExecuting for ScriptedExecutor {
    async fn run(&self, command: SimulatorCommand, _: Duration) -> TrailResult<SimulatorCommandResult> {
        self.commands.lock().unwrap().push(command.clone());
        (self.script.lock().unwrap())(&command)
    }

    fn start(&self, _: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand> {
        Arc::new(CompletedCommand)
    }
}

struct CompletedCommand;

#[async_trait]
impl SimulatorRunningCommand for CompletedCommand {
    async fn wait(&self) -> TrailResult<SimulatorCommandResult> {
        Ok(success(""))
    }

    async fn terminate(&self) -> Option<SimulatorCommandResult> {
        Some(success(""))
    }
}

pub(super) fn success(output: &str) -> SimulatorCommandResult {
    exited(0, output, "")
}

pub(super) fn exited(code: i32, output: &str, error: &str) -> SimulatorCommandResult {
    SimulatorCommandResult {
        termination: SimulatorCommandTermination::Exited(code),
        standard_output: output.to_owned(),
        standard_error: error.to_owned(),
    }
}

pub(super) fn words(words: &[&str]) -> Vec<String> {
    words.iter().map(|word| (*word).to_owned()).collect()
}

/// A guest with or without `dtpasteboardd`, under the given CoreSimulator.
pub(super) fn guest_services(pasteboard: bool, core_simulator_version: &str) -> IosSimulatorGuestServices {
    let version = core_simulator_version.to_owned();
    IosSimulatorGuestServices {
        file_exists: Arc::new(move |path| pasteboard && path.ends_with("dtpasteboardd")),
        read_property_list: Arc::new(move |_| {
            Some([("CFBundleShortVersionString".to_owned(), plist::Value::from(version.clone()))].into_iter().collect())
        }),
    }
}

pub(super) fn configuration(data_directory: &std::path::Path, xcrun: &str) -> IosSimulatorConfiguration {
    let mut configuration = IosSimulatorConfiguration::new(data_directory);
    configuration.xcrun_path = xcrun.to_owned();
    configuration
}

/// One open Session on a fake Simulator.
pub(super) struct Session {
    pub _runtime: Arc<RuntimeCoordinator>,
    pub handle: SessionHandle,
    pub device_id: DeviceId,
}

impl Session {
    pub(super) async fn open(udid: &str) -> Self {
        Self::open_namespace(DeviceNamespace::IosSimulator, udid).await
    }

    pub(super) async fn open_namespace(namespace: DeviceNamespace, udid: &str) -> Self {
        Self::open_over(namespace, udid, None).await
    }

    /// A Session whose screen is 100 by 200 points at scale 2.
    pub(super) async fn open_with_screen(udid: &str) -> Self {
        let geometry = ScreenGeometry::new(
            ScreenRect::new(0.0, 0.0, 100.0, 200.0).unwrap(),
            Some(ScreenPixelSize::new(200, 400).unwrap()),
            2.0,
            None,
            None,
            None,
        )
        .unwrap();
        let png = vec![137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 200, 0, 0, 1, 144];
        let screenshot = PlatformScreenshot::new(png, geometry, "a".repeat(64)).unwrap();
        let fixture = FakeOutputFixture::new(geometry, screenshot, HashMap::new());
        Self::open_over(DeviceNamespace::IosSimulator, udid, Some(fixture)).await
    }

    async fn open_over(namespace: DeviceNamespace, udid: &str, screen: Option<FakeOutputFixture>) -> Self {
        let device_id = DeviceId::new(namespace, udid).unwrap();
        let mut init = DeviceDescriptorInit::new(
            device_id.clone(),
            "Example Simulator",
            "test runtime",
            DeviceObservedState::Started,
            1,
        );
        init.boot_identity = Some("boot-test".to_owned());
        let device = DeviceDescriptor::new(init).unwrap();
        let adapter =
            FakeSessionAdapter::with_fixtures("simulator-tools-tests", namespace, vec![device], screen, None, None);
        let runtime = RuntimeCoordinator::new(RuntimeCoordinatorConfiguration::new(
            "simulator-tools-tests",
            vec![Arc::new(adapter)],
        ))
        .unwrap();
        let owner = SessionOwnerRequest::new(
            SessionClientKind::Test,
            "simulator-tools-tests",
            "tools.test",
            "simulator-tools-tests",
            None,
        )
        .unwrap();
        let handle = runtime.open_session(&device_id, &owner).await.unwrap();
        Self { _runtime: runtime, handle, device_id }
    }

    pub(super) fn access(&self) -> DeviceSessionAccess {
        self.handle.access().clone()
    }
}

pub(super) fn toolbox(provider: IosSimulatorToolsProvider) -> TrailToolbox {
    let providers: Vec<Arc<dyn ToolProvider>> = vec![Arc::new(provider)];
    TrailToolbox::new(providers, Arc::new(LocationAppliedStateStore::new(None))).unwrap()
}

/// Fails the test when `future` does not end, instead of hanging it.
pub(super) async fn within<T>(future: impl Future<Output = T>) -> T {
    tokio::time::timeout(Duration::from_secs(10), future).await.expect("the signal never came")
}
