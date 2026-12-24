//! A scripted device: its app and process tools, recorded in order.

use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_base::Capabilities;
use trail_ios_device_contracts::*;

#[derive(Default)]
pub struct FakeDeviceScript {
    pub installed: Vec<IosDeviceInstalledApp>,
    pub processes: Vec<IosDeviceProcess>,
    pub foreground: Vec<IosDeviceForegroundProcess>,
    /// Answers a launch; without it, launching is not supported.
    pub launch: Option<Arc<dyn Fn() -> IosDeviceLaunchedProcess + Send + Sync>>,
    /// Thrown by every call when set.
    pub failure: Option<IosDeviceServiceFailure>,
}

#[derive(Default)]
pub struct FakeDeviceServices {
    pub script: Mutex<FakeDeviceScript>,
    /// How many times any tool was asked.
    pub calls: Mutex<usize>,
    pub signals: Mutex<Vec<(u32, IosDeviceSignal)>>,
}

impl FakeDeviceServices {
    pub fn with_processes(processes: Vec<IosDeviceProcess>) -> Self {
        let services = Self::default();
        services.script.lock().unwrap().processes = processes;
        services
    }

    fn record(&self) -> Result<(), IosDeviceServiceFailure> {
        *self.calls.lock().unwrap() += 1;
        match &self.script.lock().unwrap().failure {
            Some(failure) => Err(failure.clone()),
            None => Ok(()),
        }
    }

    fn unsupported<T>(&self) -> Result<T, IosDeviceServiceFailure> {
        self.record()?;
        Err(IosDeviceServiceFailure::Unsupported("Not scripted.".into()))
    }
}

impl Capabilities for FakeDeviceServices {}

#[async_trait]
impl IosDeviceServices for FakeDeviceServices {
    async fn installed_apps(&self, _: bool) -> Result<Vec<IosDeviceInstalledApp>, IosDeviceServiceFailure> {
        self.record()?;
        Ok(self.script.lock().unwrap().installed.clone())
    }

    async fn launch_app(
        &self,
        _: &str,
        _: &[String],
        _: &HashMap<String, String>,
        _: bool,
    ) -> Result<IosDeviceLaunchedProcess, IosDeviceServiceFailure> {
        let launch = self.script.lock().unwrap().launch.clone();
        match launch {
            Some(launch) => self.record().map(|()| launch()),
            None => self.unsupported(),
        }
    }

    async fn running_processes(&self) -> Result<Vec<IosDeviceProcess>, IosDeviceServiceFailure> {
        self.record()?;
        Ok(self.script.lock().unwrap().processes.clone())
    }

    async fn foreground_processes(&self) -> Result<Vec<IosDeviceForegroundProcess>, IosDeviceServiceFailure> {
        self.record()?;
        Ok(self.script.lock().unwrap().foreground.clone())
    }

    async fn signal_process(
        &self,
        pid: u32,
        signal: IosDeviceSignal,
    ) -> Result<IosDeviceSignalDelivery, IosDeviceServiceFailure> {
        self.record()?;
        self.signals.lock().unwrap().push((pid, signal));
        Ok(IosDeviceSignalDelivery { pid, signal: signal as u32 })
    }

    async fn uninstall_app(&self, _: &str) -> Result<(), IosDeviceServiceFailure> {
        self.unsupported()
    }

    async fn install_app(&self, _: &Path) -> Result<(), IosDeviceServiceFailure> {
        self.unsupported()
    }

    async fn app_details(&self, _: &str) -> Result<IosDeviceAppDetails, IosDeviceServiceFailure> {
        self.unsupported()
    }

    async fn app_icon(&self, _: &str, _: i64) -> Result<IosDeviceAppIcon, IosDeviceServiceFailure> {
        self.unsupported()
    }

    async fn list_files(&self, _: &IosDeviceFileDomain, _: &str) -> Result<Vec<String>, IosDeviceServiceFailure> {
        self.unsupported()
    }

    async fn pull_file(&self, _: &IosDeviceFileDomain, _: &str, _: &Path) -> Result<i64, IosDeviceServiceFailure> {
        self.unsupported()
    }
}
