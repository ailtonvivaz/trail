//! The device's logs: the live stream and the finite archive, over the library's `os_trace_relay`
//! client, and the Session connection as the log tool providers see it.

use std::path::Path;
use std::sync::Arc;
use std::time::SystemTime;

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use trail_base::EventStream;

use crate::{
    IosDeviceActivitySignal, IosDeviceChannel, IosDeviceChannelEventHandler, IosDeviceGenerationAttachments,
    IosDeviceServiceFailure, IosDeviceServices, no_changes,
};

/// One log entry of the device's `os_trace_relay`, as the library delivers it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IosDeviceLogEntry {
    pub pid: u32,
    pub thread_id: u64,
    /// Microseconds since the unix epoch.
    pub timestamp_micros: i64,
    /// `notice`, `info`, `debug`, `error`, `fault` or `other`.
    pub level: String,
    pub process: String,
    pub process_path: String,
    pub image: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subsystem: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub category: Option<String>,
    pub message: String,
    /// The library cut the message (it was longer than the per-entry limit).
    pub truncated: bool,
}

/// What one element of the log channel carries: a batch of entries plus what was lost since the
/// previous batch.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct IosDeviceLogBatch {
    pub entries: Vec<IosDeviceLogEntry>,
    /// Entries the library dropped because its bounded queue was full (the host consumed too
    /// slowly).
    pub dropped: i64,
    /// Packets from the device that did not decode.
    pub malformed: i64,
}

impl IosDeviceLogBatch {
    /// The batch of a channel element; fails when the element is not a batch.
    pub fn decode(element: &[u8]) -> Result<Self, serde_json::Error> {
        serde_json::from_slice(element)
    }
}

/// Which lines a live stream asks the device for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IosDeviceLogLines {
    /// Every line but the debug ones: what a stream that stays open asks for. With them every
    /// process of the device sends its own, whichever one the stream is for; the device's log
    /// service falls behind, and a process that logs waits for it.
    AllButDebug,
    /// Debug lines too, where what is read comes only in them.
    All,
}

/// The device's logs. Separate from [`IosDeviceServices`] so the logs add nothing to the trait the
/// others share.
#[async_trait]
pub trait IosDeviceLogServices: Send + Sync {
    /// Opens the live stream. `pid` keeps only that process; `None` is the whole device. Without
    /// debug lines every reader of the generation shares one stream of the whole device, filtered in the library. `events` is called from the generation's thread with `Element` = one
    /// `IosDeviceLogBatch` (JSON), then `Ended`; it must not block. `close()` of the channel ends the
    /// stream: no event after it returns.
    async fn open_log_stream(
        &self,
        pid: Option<u32>,
        lines: IosDeviceLogLines,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure>;

    /// Writes the device's log archive from `since` on, at most `size_limit_bytes`, to
    /// `destination`: the tar stream of a `.logarchive` the device builds. Returns the bytes written.
    async fn write_log_archive(
        &self,
        since: SystemTime,
        size_limit_bytes: u64,
        destination: &Path,
    ) -> Result<i64, IosDeviceServiceFailure>;
}

/// The Session connection of a physical iPhone, as the log tool providers see it. Narrow on purpose:
/// providers borrow it and never keep it.
#[async_trait]
pub trait IosDeviceLogsConnection: Send + Sync {
    /// Apps and processes, for resolving an application to its pid.
    fn device_services(&self) -> Result<Arc<dyn IosDeviceServices>, IosDeviceServiceFailure>;

    fn log_services(&self) -> Result<Arc<dyn IosDeviceLogServices>, IosDeviceServiceFailure>;

    /// Fires when Trail acted on the device (launch, activation, URL, input): the log companion's cue
    /// to look for the application's process again. No timer does it.
    fn activity(&self) -> Arc<IosDeviceActivitySignal> {
        Arc::new(IosDeviceActivitySignal::new())
    }

    /// Signals when the Session's selected application changes. A launch selects its app after
    /// `activity` fired, so the log companion needs both.
    fn selected_application_changes(&self) -> EventStream<()> {
        no_changes()
    }

    /// The Session's selected application (the app under test), `None` when there is none.
    async fn selected_application_id(&self) -> Option<String> {
        None
    }

    /// What tool providers keep for this generation (the log ring). A connection without storage
    /// gets a fresh one per call: nothing is shared, so nothing is wrongly kept.
    fn attachments(&self) -> Arc<IosDeviceGenerationAttachments> {
        Arc::new(IosDeviceGenerationAttachments::new())
    }
}
