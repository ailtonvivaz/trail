//! A scripted device: its app and process tools, recorded in order.

use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_base::{Capabilities, CapabilityRequest};
use trail_ios_device_contracts::*;

#[derive(Default)]
pub struct FakeDeviceScript {
    pub installed: Vec<IosDeviceInstalledApp>,
    pub processes: Vec<IosDeviceProcess>,
    pub foreground: Vec<IosDeviceForegroundProcess>,
    /// What the readings after the next one list.
    pub next_foreground: Option<Vec<IosDeviceForegroundProcess>>,
    /// Answers a launch; without it, launching is not supported.
    pub launch: Option<Arc<dyn Fn() -> IosDeviceLaunchedProcess + Send + Sync>>,
    /// Answers what the configuration service says of VoiceOver; without it, there is no such service.
    pub voice_over: Option<bool>,
    /// Runs when a process is signalled.
    pub on_signal: Option<Arc<dyn Fn() + Send + Sync>>,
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

impl Capabilities for FakeDeviceServices {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        if self.script.lock().unwrap().voice_over.is_some() {
            request.offer::<dyn IosCoreDeviceInvoking>(|| self.clone());
        }
    }
}

#[async_trait]
impl IosCoreDeviceInvoking for FakeDeviceServices {
    async fn invoke(
        &self,
        _: &str,
        _: Option<&str>,
        action: Option<&str>,
        _: &[u8],
    ) -> Result<Vec<u8>, IosDeviceServiceFailure> {
        self.record()?;
        let voice_over = self.script.lock().unwrap().voice_over;
        match voice_over.filter(|_| action.is_some_and(|action| action.ends_with(".getvoiceover"))) {
            Some(enabled) => Ok(format!(
                "<plist version=\"1.0\"><dict><key>voiceOverConfiguration</key><dict><key>enabled</key><{enabled}/>\
                 </dict></dict></plist>"
            )
            .into_bytes()),
            None => Err(IosDeviceServiceFailure::Unsupported("Not scripted.".into())),
        }
    }

    async fn open_channel(
        &self,
        _: &str,
        _: &str,
        _: &[u8],
        _: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        self.unsupported()
    }
}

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
        let mut script = self.script.lock().unwrap();
        let foreground = script.foreground.clone();
        if let Some(next) = script.next_foreground.take() {
            script.foreground = next;
        }
        Ok(foreground)
    }

    async fn signal_process(
        &self,
        pid: u32,
        signal: IosDeviceSignal,
    ) -> Result<IosDeviceSignalDelivery, IosDeviceServiceFailure> {
        self.record()?;
        self.signals.lock().unwrap().push((pid, signal));
        let on_signal = self.script.lock().unwrap().on_signal.clone();
        if let Some(on_signal) = on_signal {
            on_signal();
        }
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
