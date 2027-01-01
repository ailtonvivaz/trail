//! The device-state tools: location simulation, the clipboard, appearance and accessibility settings, and the
//! performance and HTTP recording channels.

use std::sync::Arc;

use async_trait::async_trait;
use trail_ios_device_contracts::{
    IosDeviceChannel, IosDeviceChannelEventHandler, IosDeviceClipboardServices, IosDeviceClipboardSnapshot,
    IosDeviceConfigurationServices, IosDeviceConfigurationSetting, IosDeviceConfigurationSnapshot,
    IosDeviceLocationServices, IosDevicePerformanceServices, IosDeviceServiceFailure, IosDeviceServicesJson,
    IosHttpArchiveService,
};
use trail_logging::LogValue;

use crate::IdeviceGeneration;
use crate::native::{ChannelHandler, ChannelOpening, NativeGeneration};
use crate::services::is_failed_ack;

impl IdeviceGeneration {
    /// An event channel of the state and tool services, named `what` in its failures.
    pub(crate) async fn open_state_channel(
        &self,
        what: &'static str,
        events: IosDeviceChannelEventHandler,
        open: impl FnOnce(&NativeGeneration, ChannelHandler) -> ChannelOpening + Send + 'static,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        self.open_event_channel(events, open, format!("The {what} channel opened without a handle."), |error| {
            crate::STATE_LOG.debug(
                "an unreadable channel open could not be ended",
                &[
                    ("what", LogValue::private(what)),
                    ("error.type", LogValue::error_type(error)),
                    ("error", LogValue::error(error)),
                ],
            );
        })
        .await
    }
}

#[async_trait]
impl IosDeviceLocationServices for IdeviceGeneration {
    async fn simulate_location(&self, latitude: f64, longitude: f64) -> Result<(), IosDeviceServiceFailure> {
        let json = self.tool_json(move |native| native.simulate_location(latitude, longitude, is_failed_ack)).await?;
        IosDeviceServicesJson::decode_ack(&json)
    }

    async fn clear_simulated_location(&self) -> Result<(), IosDeviceServiceFailure> {
        let json = self.tool_json(|native| native.clear_location(is_failed_ack)).await?;
        IosDeviceServicesJson::decode_ack(&json)
    }
}

#[async_trait]
impl IosDeviceClipboardServices for IdeviceGeneration {
    async fn read_clipboard(&self) -> Result<IosDeviceClipboardSnapshot, IosDeviceServiceFailure> {
        let json = self.tool_json(NativeGeneration::pasteboard).await?;
        IosDeviceServicesJson::decode_clipboard(&json)
    }

    async fn write_clipboard_text(&self, text: &str) -> Result<(), IosDeviceServiceFailure> {
        let text = text.to_owned();
        let json = self.tool_json(move |native| native.set_pasteboard_text(&text)).await?;
        IosDeviceServicesJson::decode_ack(&json)
    }

    async fn open_clipboard_changes(
        &self,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        self.open_state_channel("clipboard changes", events, |native, handler| native.open_pasteboard_changes(handler))
            .await
    }
}

#[async_trait]
impl IosDeviceConfigurationServices for IdeviceGeneration {
    async fn read_settings(&self) -> Result<IosDeviceConfigurationSnapshot, IosDeviceServiceFailure> {
        let json = self.tool_json(NativeGeneration::configuration).await?;
        IosDeviceServicesJson::decode_configuration(&json)
    }

    async fn apply_setting(
        &self,
        setting: IosDeviceConfigurationSetting,
        value_json: &str,
    ) -> Result<(), IosDeviceServiceFailure> {
        let value = value_json.to_owned();
        let json = self.tool_json(move |native| native.set_configuration(setting.as_str(), &value)).await?;
        IosDeviceServicesJson::decode_ack(&json)
    }
}

#[async_trait]
impl IosDevicePerformanceServices for IdeviceGeneration {
    async fn open_sysmon(
        &self,
        pid: Option<u32>,
        interval_milliseconds: u32,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        let pid = pid.map_or(-1, i64::from);
        self.open_state_channel("CPU and memory sampling", events, move |native, handler| {
            native.open_sysmontap(pid, interval_milliseconds, handler)
        })
        .await
    }

    async fn open_graphics(
        &self,
        interval_milliseconds: u32,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        self.open_state_channel("frame-rate sampling", events, move |native, handler| {
            native.open_graphics(interval_milliseconds, handler)
        })
        .await
    }
}

#[async_trait]
impl IosHttpArchiveService for IdeviceGeneration {
    async fn open_http_archive(
        &self,
        pid: u32,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        self.open_state_channel("HTTP recording", events, move |native, handler| native.open_http_archive(pid, handler))
            .await
    }

    async fn clear_http_archive(&self) -> Result<(), IosDeviceServiceFailure> {
        let json = self.tool_json(NativeGeneration::clear_http_archive).await?;
        IosDeviceServicesJson::decode_ack(&json)
    }
}
