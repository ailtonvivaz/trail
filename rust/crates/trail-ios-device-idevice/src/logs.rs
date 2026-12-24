//! The device logs: the `os_trace_relay` stream as a channel and the archive as a finite call.

use std::path::Path;
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use trail_ios_device_contracts::{
    IosDeviceChannel, IosDeviceChannelEventHandler, IosDeviceLogLines, IosDeviceLogServices, IosDeviceServiceFailure,
    IosDeviceServicesJson,
};
use trail_logging::LogValue;

use crate::IdeviceGeneration;

#[async_trait]
impl IosDeviceLogServices for IdeviceGeneration {
    async fn open_log_stream(
        &self,
        pid: Option<u32>,
        lines: IosDeviceLogLines,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        let pid = pid.map_or(-1, i64::from);
        self.open_event_channel(
            events,
            move |native, handler| native.open_os_trace(pid, lines, handler),
            "The log stream opened without a handle.".into(),
            |error| {
                crate::LOGS_LOG.debug(
                    "an unreadable log stream open could not be ended",
                    &[("error.type", LogValue::error_type(error)), ("error", LogValue::error(error))],
                );
            },
        )
        .await
    }

    async fn write_log_archive(
        &self,
        since: SystemTime,
        size_limit_bytes: u64,
        destination: &Path,
    ) -> Result<i64, IosDeviceServiceFailure> {
        // A time before the epoch asks from its start.
        let start = since.duration_since(UNIX_EPOCH).map_or(0, |elapsed| elapsed.as_secs());
        let destination = destination.to_string_lossy().into_owned();
        let json =
            self.tool_json(move |native| native.write_log_archive(start, size_limit_bytes, &destination)).await?;
        IosDeviceServicesJson::decode_archive(&json)
    }
}
