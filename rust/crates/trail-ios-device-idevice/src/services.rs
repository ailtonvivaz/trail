//! The device tools: typed operations and the generic CoreDevice primitives. They run beside the generation's
//! turn, so a slow tool never holds up input; closing the generation waits for them.

use std::collections::{BTreeMap, HashMap};
use std::path::Path;
use std::sync::Arc;

use async_trait::async_trait;
use serde::Serialize;
use trail_ios_device_contracts::{
    IosCoreDeviceInvoking, IosDeviceAppDetails, IosDeviceAppIcon, IosDeviceChannel, IosDeviceChannelEventHandler,
    IosDeviceFileDomain, IosDeviceForegroundProcess, IosDeviceInstalledApp, IosDeviceLaunchedProcess, IosDeviceProcess,
    IosDeviceServiceFailure, IosDeviceServices, IosDeviceServicesJson, IosDeviceSignal, IosDeviceSignalDelivery,
};
use trail_logging::LogValue;

use crate::IdeviceGeneration;
use crate::native::NativeGeneration;
use crate::serial::blocking;

/// Largest file a pull accepts unless the caller says otherwise. The callers pull crash reports (tens of KB to a
/// few MB) and app preference plists (KB); 32 MiB leaves room for a very deep crash report and stays far from
/// the memory of the daemon, because the library holds the whole file in memory while it arrives.
const DEFAULT_PULL_LIMIT_BYTES: u64 = 32 * 1024 * 1024;

pub(crate) fn closed_failure() -> IosDeviceServiceFailure {
    IosDeviceServiceFailure::TunnelLost("The physical device session is closed.".into())
}

pub(crate) fn silent_failure() -> IosDeviceServiceFailure {
    IosDeviceServiceFailure::Other("The physical device library returned nothing.".into())
}

/// Whether an acknowledgement does not confirm its operation.
pub(crate) fn is_failed_ack(json: &[u8]) -> bool {
    IosDeviceServicesJson::decode_ack(json).is_err()
}

fn json_text(value: &impl Serialize, what: &str) -> Result<String, IosDeviceServiceFailure> {
    serde_json::to_string(value)
        .map_err(|_| IosDeviceServiceFailure::Rejected(format!("The {what} could not be encoded.")))
}

impl IdeviceGeneration {
    /// One library call that answers a JSON string; `None` (closed, or nothing returned) reads as closed.
    pub(crate) async fn tool_json(
        &self,
        body: impl FnOnce(&NativeGeneration) -> Option<Vec<u8>> + Send + 'static,
    ) -> Result<Vec<u8>, IosDeviceServiceFailure> {
        let native = self.native.clone();
        blocking(move || body(&native)).await.ok_or_else(closed_failure)
    }

    /// Copies one file to `destination`. `max_bytes` is enforced by the library before the file is allocated or
    /// written.
    pub async fn pull_file_within(
        &self,
        domain: &IosDeviceFileDomain,
        path: &str,
        destination: &Path,
        max_bytes: u64,
    ) -> Result<i64, IosDeviceServiceFailure> {
        let domain = domain.clone();
        let path = path.to_owned();
        let destination = destination.to_string_lossy().into_owned();
        let json = self
            .tool_json(move |native| {
                native.pull_file(domain.wire_name(), domain.identifier(), &path, &destination, max_bytes)
            })
            .await?;
        IosDeviceServicesJson::decode_pulled(&json)
    }
}

#[async_trait]
impl IosDeviceServices for IdeviceGeneration {
    async fn installed_apps(
        &self,
        include_hidden: bool,
    ) -> Result<Vec<IosDeviceInstalledApp>, IosDeviceServiceFailure> {
        let json = self.tool_json(move |native| native.apps(include_hidden)).await?;
        IosDeviceServicesJson::decode_apps(&json)
    }

    async fn launch_app(
        &self,
        bundle_identifier: &str,
        arguments: &[String],
        environment: &HashMap<String, String>,
        terminate_existing: bool,
    ) -> Result<IosDeviceLaunchedProcess, IosDeviceServiceFailure> {
        let arguments = json_text(&arguments, "launch arguments")?;
        let environment = json_text(&environment.iter().collect::<BTreeMap<_, _>>(), "launch environment")?;
        let bundle = bundle_identifier.to_owned();
        let json = self
            .tool_json(move |native| native.launch_app(&bundle, &arguments, &environment, terminate_existing))
            .await?;
        IosDeviceServicesJson::decode_launch(&json)
    }

    async fn running_processes(&self) -> Result<Vec<IosDeviceProcess>, IosDeviceServiceFailure> {
        let json = self.tool_json(NativeGeneration::processes).await?;
        IosDeviceServicesJson::decode_processes(&json)
    }

    async fn foreground_processes(&self) -> Result<Vec<IosDeviceForegroundProcess>, IosDeviceServiceFailure> {
        let json = self.tool_json(NativeGeneration::foreground_processes).await?;
        IosDeviceServicesJson::decode_foreground_processes(&json)
    }

    async fn signal_process(
        &self,
        pid: u32,
        signal: IosDeviceSignal,
    ) -> Result<IosDeviceSignalDelivery, IosDeviceServiceFailure> {
        let json = self.tool_json(move |native| native.signal_process(pid, signal as u32)).await?;
        IosDeviceServicesJson::decode_signal(&json)
    }

    async fn uninstall_app(&self, bundle_identifier: &str) -> Result<(), IosDeviceServiceFailure> {
        let bundle = bundle_identifier.to_owned();
        let json = self.tool_json(move |native| native.uninstall_app(&bundle)).await?;
        IosDeviceServicesJson::decode_ack(&json)
    }

    async fn install_app(&self, url: &Path) -> Result<(), IosDeviceServiceFailure> {
        let path = url.to_string_lossy().into_owned();
        let json = self.tool_json(move |native| native.install_app(&path)).await?;
        IosDeviceServicesJson::decode_ack(&json)
    }

    async fn app_details(&self, bundle_identifier: &str) -> Result<IosDeviceAppDetails, IosDeviceServiceFailure> {
        let bundle = bundle_identifier.to_owned();
        let json = self.tool_json(move |native| native.app_details(&bundle)).await?;
        IosDeviceServicesJson::decode_details(&json)
    }

    async fn app_icon(&self, bundle_identifier: &str, side: i64) -> Result<IosDeviceAppIcon, IosDeviceServiceFailure> {
        let side = u32::try_from(side)
            .ok()
            .filter(|side| (1..=1024).contains(side))
            .ok_or_else(|| IosDeviceServiceFailure::Rejected("The icon side must be 1...1024.".into()))?;
        let bundle = bundle_identifier.to_owned();
        let native = self.native.clone();
        let (png, json) = blocking(move || native.app_icon(&bundle, side)).await.ok_or_else(closed_failure)?;
        let json = json.ok_or_else(silent_failure)?;
        IosDeviceServicesJson::decode_icon(&json, png)
    }

    async fn list_files(
        &self,
        domain: &IosDeviceFileDomain,
        path: &str,
    ) -> Result<Vec<String>, IosDeviceServiceFailure> {
        let domain = domain.clone();
        let path = path.to_owned();
        let json =
            self.tool_json(move |native| native.list_files(domain.wire_name(), domain.identifier(), &path)).await?;
        IosDeviceServicesJson::decode_entries(&json)
    }

    async fn pull_file(
        &self,
        domain: &IosDeviceFileDomain,
        path: &str,
        destination: &Path,
    ) -> Result<i64, IosDeviceServiceFailure> {
        self.pull_file_within(domain, path, destination, DEFAULT_PULL_LIMIT_BYTES).await
    }

    async fn open_termination_monitor(
        &self,
        pid: u32,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        self.open_state_channel("process termination", events, move |native, handler| {
            native.open_termination_monitor(pid, handler)
        })
        .await
    }

    async fn open_notifications(
        &self,
        names: &[String],
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        let names = json_text(&names, "notification names")?;
        self.open_state_channel("notifications", events, move |native, handler| {
            native.open_notifications(&names, handler)
        })
        .await
    }

    async fn open_regional_watch(
        &self,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        self.open_state_channel("regional changes", events, |native, handler| native.open_regional_watch(handler)).await
    }
}

#[async_trait]
impl IosCoreDeviceInvoking for IdeviceGeneration {
    async fn invoke(
        &self,
        service: &str,
        feature: Option<&str>,
        action: Option<&str>,
        input: &[u8],
    ) -> Result<Vec<u8>, IosDeviceServiceFailure> {
        let service = service.to_owned();
        let feature = feature.map(str::to_owned);
        let action = action.map(str::to_owned);
        let input = input.to_vec();
        let native = self.native.clone();
        let (plist, json) = blocking(move || native.invoke(&service, feature.as_deref(), action.as_deref(), &input))
            .await
            .ok_or_else(closed_failure)?;
        let json = json.ok_or_else(silent_failure)?;
        IosDeviceServicesJson::decode_ack(&json)?;
        Ok(plist.unwrap_or_default())
    }

    async fn open_channel(
        &self,
        service: &str,
        feature: &str,
        input: &[u8],
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        let target = service.to_owned();
        let feature = feature.to_owned();
        let input = input.to_vec();
        self.open_event_channel(
            events,
            move |native, handler| native.open_coredevice_stream(&target, &feature, &input, handler),
            "The channel opened without a handle.".into(),
            |error| {
                crate::SERVICES_LOG.debug(
                    "an unreadable channel open could not be ended",
                    &[
                        ("service", LogValue::hash(service)),
                        ("error.type", LogValue::error_type(error)),
                        ("error", LogValue::error(error)),
                    ],
                );
            },
        )
        .await
    }
}
