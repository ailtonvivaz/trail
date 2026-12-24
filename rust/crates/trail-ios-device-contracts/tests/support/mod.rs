//! A device services fake that also takes the generic invoke.

#![allow(dead_code)]

use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use tokio::sync::watch;
use trail_base::{Capabilities, CapabilityRequest};
use trail_ios_device_contracts::*;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Invocation {
    pub service: String,
    pub feature: Option<String>,
    pub action: Option<String>,
    pub input: Vec<u8>,
}

#[derive(Default)]
pub struct FakeState {
    pub calls: Vec<Invocation>,
    pub answer: Vec<u8>,
    pub failure: Option<IosDeviceServiceFailure>,
    pub foreground_processes: Vec<IosDeviceForegroundProcess>,
    pub foreground_readings_started: usize,
    /// A foreground reading takes the list when it starts and answers once this opens.
    pub foreground_gate: Option<watch::Receiver<bool>>,
}

#[derive(Default)]
pub struct FakeServices(pub Mutex<FakeState>);

impl Capabilities for FakeServices {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn IosCoreDeviceInvoking>(|| self.clone());
    }
}

fn refused<T>() -> Result<T, IosDeviceServiceFailure> {
    Err(IosDeviceServiceFailure::Refused("no".into()))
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
        let mut state = self.0.lock().unwrap();
        if let Some(failure) = state.failure.clone() {
            return Err(failure);
        }
        state.calls.push(Invocation {
            service: service.into(),
            feature: feature.map(Into::into),
            action: action.map(Into::into),
            input: input.to_vec(),
        });
        Ok(state.answer.clone())
    }

    async fn open_channel(
        &self,
        _service: &str,
        _feature: &str,
        _input: &[u8],
        _events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        refused()
    }
}

#[async_trait]
impl IosDeviceServices for FakeServices {
    async fn installed_apps(&self, _hidden: bool) -> Result<Vec<IosDeviceInstalledApp>, IosDeviceServiceFailure> {
        Ok(Vec::new())
    }

    async fn launch_app(
        &self,
        _bundle_identifier: &str,
        _arguments: &[String],
        _environment: &HashMap<String, String>,
        _terminate_existing: bool,
    ) -> Result<IosDeviceLaunchedProcess, IosDeviceServiceFailure> {
        Ok(IosDeviceLaunchedProcess::new(1))
    }

    async fn running_processes(&self) -> Result<Vec<IosDeviceProcess>, IosDeviceServiceFailure> {
        Ok(Vec::new())
    }

    async fn foreground_processes(&self) -> Result<Vec<IosDeviceForegroundProcess>, IosDeviceServiceFailure> {
        let (listed, gate) = {
            let mut state = self.0.lock().unwrap();
            state.foreground_readings_started += 1;
            (state.foreground_processes.clone(), state.foreground_gate.clone())
        };
        if let Some(mut gate) = gate {
            gate.wait_for(|open| *open).await.unwrap();
        }
        Ok(listed)
    }

    async fn signal_process(
        &self,
        pid: u32,
        signal: IosDeviceSignal,
    ) -> Result<IosDeviceSignalDelivery, IosDeviceServiceFailure> {
        Ok(IosDeviceSignalDelivery { pid, signal: signal as u32 })
    }

    async fn uninstall_app(&self, _bundle_identifier: &str) -> Result<(), IosDeviceServiceFailure> {
        Ok(())
    }

    async fn install_app(&self, _url: &Path) -> Result<(), IosDeviceServiceFailure> {
        Ok(())
    }

    async fn app_details(&self, _bundle_identifier: &str) -> Result<IosDeviceAppDetails, IosDeviceServiceFailure> {
        refused()
    }

    async fn app_icon(
        &self,
        _bundle_identifier: &str,
        _side: i64,
    ) -> Result<IosDeviceAppIcon, IosDeviceServiceFailure> {
        refused()
    }

    async fn list_files(
        &self,
        _domain: &IosDeviceFileDomain,
        _path: &str,
    ) -> Result<Vec<String>, IosDeviceServiceFailure> {
        Ok(Vec::new())
    }

    async fn pull_file(
        &self,
        _domain: &IosDeviceFileDomain,
        _path: &str,
        _destination: &Path,
    ) -> Result<i64, IosDeviceServiceFailure> {
        Ok(0)
    }
}
