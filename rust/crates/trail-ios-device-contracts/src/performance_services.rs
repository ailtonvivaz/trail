//! CPU/memory and frame-rate sampling over the instruments hub.

use std::sync::Arc;

use async_trait::async_trait;
use serde::Deserialize;

use crate::{IosDeviceChannel, IosDeviceChannelEventHandler, IosDeviceServiceFailure};

#[derive(Debug, Clone, Copy, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IosDeviceSysmonSystem {
    /// Total CPU load across cores, percent of one core times the core count as the device reports
    /// it.
    pub cpu_total_load: Option<f64>,
    pub enabled_cpus: Option<i64>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IosDeviceSysmonProcess {
    pub pid: u32,
    pub name: Option<String>,
    pub cpu_usage: Option<f64>,
    pub phys_footprint_bytes: Option<u64>,
    pub resident_bytes: Option<u64>,
    pub virtual_bytes: Option<u64>,
    pub thread_count: Option<i64>,
    pub disk_read_bytes: Option<u64>,
    pub disk_written_bytes: Option<u64>,
}

/// One CPU/memory sample (`sysmontap`). Counters the device did not report are `None`.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IosDeviceSysmonSample {
    /// Microseconds since the unix epoch on the Mac, when the sample was read.
    pub timestamp_micros: i64,
    pub system: IosDeviceSysmonSystem,
    /// The asked process' row; `None` when no pid was asked for or the pid is not in the sample.
    pub process: Option<IosDeviceSysmonProcess>,
}

impl IosDeviceSysmonSample {
    pub fn decode(element: &[u8]) -> Result<Self, serde_json::Error> {
        serde_json::from_slice(element)
    }
}

/// One frame-rate sample (`graphics.opengl`): Core Animation FPS and GPU memory of the whole device.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IosDeviceGraphicsSample {
    pub timestamp_micros: i64,
    pub fps: Option<f64>,
    pub gpu_allocated_bytes: u64,
    pub gpu_in_use_bytes: u64,
    pub gpu_driver_in_use_bytes: u64,
    pub gpu_bundle: String,
    pub recovery_count: u64,
}

impl IosDeviceGraphicsSample {
    pub fn decode(element: &[u8]) -> Result<Self, serde_json::Error> {
        serde_json::from_slice(element)
    }
}

/// Developer disk image required; without one the open is `Unsupported`. Each source is a channel;
/// `events` receives `Element` = one sample (JSON), then `Ended`, and must not block.
#[async_trait]
pub trait IosDevicePerformanceServices: Send + Sync {
    /// `pid` `None` samples the system only; otherwise the sample also carries that process' row.
    async fn open_sysmon(
        &self,
        pid: Option<u32>,
        interval_milliseconds: u32,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure>;

    async fn open_graphics(
        &self,
        interval_milliseconds: u32,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure>;
}
