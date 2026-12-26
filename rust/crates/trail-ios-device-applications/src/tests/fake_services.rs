//! A scripted `IosDeviceServices` + `IosCoreDeviceInvoking`: answers what the test set up and
//! records what was asked, in order.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use trail_base::{Capabilities, CapabilityRequest};
use trail_ios_device_contracts::{
    IosCoreDeviceInvoking, IosDeviceAppDetails, IosDeviceAppIcon, IosDeviceChannel, IosDeviceChannelEventHandler,
    IosDeviceFileDomain, IosDeviceForegroundProcess, IosDeviceInstalledApp, IosDeviceLaunchedProcess, IosDeviceProcess,
    IosDeviceServiceFailure, IosDeviceServices, IosDeviceSignal, IosDeviceSignalDelivery,
};

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Call {
    InstalledApps(bool),
    Launch { bundle_identifier: String, arguments: Vec<String>, environment: usize, terminate_existing: bool },
    Processes,
    ForegroundProcesses,
    Signal(u32, IosDeviceSignal),
    Uninstall(String),
    Icon(String, i64),
    Install(PathBuf),
    Details(String),
    ListFiles(String),
    PullFile(String),
    Invoke { service: String, feature: Option<String>, action: Option<String> },
    OpenChannel(String),
}

#[derive(Clone)]
pub(crate) struct Script {
    pub(crate) apps: Vec<IosDeviceInstalledApp>,
    /// An uninstall is accepted and the app stays in the list.
    pub(crate) keeps_uninstalled: bool,
    pub(crate) processes: Vec<IosDeviceProcess>,
    pub(crate) foreground_processes: Vec<IosDeviceForegroundProcess>,
    /// `None` = the app is not installed: refused.
    pub(crate) details: Option<IosDeviceAppDetails>,
    pub(crate) icon: IosDeviceAppIcon,
    /// Answered by every call when set.
    pub(crate) failure: Option<IosDeviceServiceFailure>,
}

impl Default for Script {
    fn default() -> Self {
        Self {
            apps: Vec::new(),
            keeps_uninstalled: false,
            processes: Vec::new(),
            foreground_processes: Vec::new(),
            details: None,
            icon: IosDeviceAppIcon { png: vec![0x89], pixel_width: 60.0, pixel_height: 60.0, is_placeholder: false },
            failure: None,
        }
    }
}

#[derive(Default)]
struct State {
    script: Script,
    calls: Vec<Call>,
    invoke_inputs: Vec<Vec<u8>>,
}

#[derive(Default)]
pub(crate) struct FakeServices {
    state: Mutex<State>,
}

impl FakeServices {
    pub(crate) fn new(script: Script) -> Arc<Self> {
        Arc::new(Self { state: Mutex::new(State { script, ..State::default() }) })
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn calls(&self) -> Vec<Call> {
        self.state().calls.clone()
    }

    pub(crate) fn invoke_inputs(&self) -> Vec<Vec<u8>> {
        self.state().invoke_inputs.clone()
    }

    pub(crate) fn update(&self, change: impl FnOnce(&mut Script)) {
        change(&mut self.state().script);
    }

    fn record(&self, call: Call) -> Result<Script, IosDeviceServiceFailure> {
        let mut state = self.state();
        state.calls.push(call);
        match &state.script.failure {
            Some(failure) => Err(failure.clone()),
            None => Ok(state.script.clone()),
        }
    }
}

impl Capabilities for FakeServices {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn IosCoreDeviceInvoking>(|| self.clone());
    }
}

#[async_trait]
impl IosDeviceServices for FakeServices {
    async fn installed_apps(
        &self,
        include_hidden: bool,
    ) -> Result<Vec<IosDeviceInstalledApp>, IosDeviceServiceFailure> {
        Ok(self.record(Call::InstalledApps(include_hidden))?.apps)
    }

    async fn launch_app(
        &self,
        bundle_identifier: &str,
        arguments: &[String],
        environment: &HashMap<String, String>,
        terminate_existing: bool,
    ) -> Result<IosDeviceLaunchedProcess, IosDeviceServiceFailure> {
        self.record(Call::Launch {
            bundle_identifier: bundle_identifier.into(),
            arguments: arguments.to_vec(),
            environment: environment.len(),
            terminate_existing,
        })?;
        Ok(IosDeviceLaunchedProcess::new(100))
    }

    async fn running_processes(&self) -> Result<Vec<IosDeviceProcess>, IosDeviceServiceFailure> {
        Ok(self.record(Call::Processes)?.processes)
    }

    async fn foreground_processes(&self) -> Result<Vec<IosDeviceForegroundProcess>, IosDeviceServiceFailure> {
        Ok(self.record(Call::ForegroundProcesses)?.foreground_processes)
    }

    async fn signal_process(
        &self,
        pid: u32,
        signal: IosDeviceSignal,
    ) -> Result<IosDeviceSignalDelivery, IosDeviceServiceFailure> {
        self.record(Call::Signal(pid, signal))?;
        Ok(IosDeviceSignalDelivery { pid, signal: signal as u32 })
    }

    async fn uninstall_app(&self, bundle_identifier: &str) -> Result<(), IosDeviceServiceFailure> {
        if !self.record(Call::Uninstall(bundle_identifier.into()))?.keeps_uninstalled {
            self.update(|script| script.apps.retain(|app| app.bundle_identifier != bundle_identifier));
        }
        Ok(())
    }

    async fn install_app(&self, url: &Path) -> Result<(), IosDeviceServiceFailure> {
        self.record(Call::Install(url.to_path_buf()))?;
        Ok(())
    }

    async fn app_details(&self, bundle_identifier: &str) -> Result<IosDeviceAppDetails, IosDeviceServiceFailure> {
        self.record(Call::Details(bundle_identifier.into()))?
            .details
            .ok_or_else(|| IosDeviceServiceFailure::Refused(format!("{bundle_identifier} is not installed")))
    }

    async fn app_icon(&self, bundle_identifier: &str, side: i64) -> Result<IosDeviceAppIcon, IosDeviceServiceFailure> {
        Ok(self.record(Call::Icon(bundle_identifier.into(), side))?.icon)
    }

    async fn list_files(
        &self,
        _domain: &IosDeviceFileDomain,
        path: &str,
    ) -> Result<Vec<String>, IosDeviceServiceFailure> {
        self.record(Call::ListFiles(path.into()))?;
        Ok(Vec::new())
    }

    async fn pull_file(
        &self,
        _domain: &IosDeviceFileDomain,
        path: &str,
        _destination: &Path,
    ) -> Result<i64, IosDeviceServiceFailure> {
        self.record(Call::PullFile(path.into()))?;
        Ok(0)
    }
}

#[async_trait]
impl IosCoreDeviceInvoking for FakeServices {
    async fn invoke(
        &self,
        service: &str,
        feature: Option<&str>,
        action: Option<&str>,
        input: &[u8],
    ) -> Result<Vec<u8>, IosDeviceServiceFailure> {
        self.state().invoke_inputs.push(input.to_vec());
        self.record(Call::Invoke {
            service: service.into(),
            feature: feature.map(str::to_owned),
            action: action.map(str::to_owned),
        })?;
        Ok(Vec::new())
    }

    async fn open_channel(
        &self,
        service: &str,
        _feature: &str,
        _input: &[u8],
        _events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        self.record(Call::OpenChannel(service.into()))?;
        Err(IosDeviceServiceFailure::Unsupported("This fake opens no channel.".into()))
    }
}
