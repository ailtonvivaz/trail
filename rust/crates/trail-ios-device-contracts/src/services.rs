//! The typed device tools of a physical iPhone and the generic CoreDevice primitives.

use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;

use async_trait::async_trait;
use trail_base::Capabilities;

use crate::{
    IosDeviceAppDetails, IosDeviceAppIcon, IosDeviceChannelEvent, IosDeviceFileDomain, IosDeviceForegroundProcess,
    IosDeviceInstalledApp, IosDeviceLaunchedProcess, IosDeviceProcess, IosDeviceServiceFailure, IosDeviceSignal,
    IosDeviceSignalDelivery,
};

pub type IosDeviceChannelEventHandler = Arc<dyn Fn(IosDeviceChannelEvent) + Send + Sync>;

/// An open event channel of a generation.
#[async_trait]
pub trait IosDeviceChannel: Send + Sync {
    /// Ends the channel: no event is delivered after it returns.
    async fn close(&self) -> Result<(), IosDeviceServiceFailure>;
}

/// One method per operation, each over its vendor wrapper in the device library.
#[async_trait]
pub trait IosDeviceServices: Capabilities {
    /// User and system apps; App Clips and internal builds are not listed.
    async fn installed_apps(&self, include_hidden: bool)
    -> Result<Vec<IosDeviceInstalledApp>, IosDeviceServiceFailure>;

    async fn launch_app(
        &self,
        bundle_identifier: &str,
        arguments: &[String],
        environment: &HashMap<String, String>,
        terminate_existing: bool,
    ) -> Result<IosDeviceLaunchedProcess, IosDeviceServiceFailure>;

    async fn running_processes(&self) -> Result<Vec<IosDeviceProcess>, IosDeviceServiceFailure>;

    /// The running processes with the device's foreground flag (needs the developer disk image:
    /// `Unsupported` without it). One call is ~600 processes in ~0.7 s.
    async fn foreground_processes(&self) -> Result<Vec<IosDeviceForegroundProcess>, IosDeviceServiceFailure> {
        Err(IosDeviceServiceFailure::Unsupported(
            "This device connection does not report the foreground process.".into(),
        ))
    }

    async fn signal_process(
        &self,
        pid: u32,
        signal: IosDeviceSignal,
    ) -> Result<IosDeviceSignalDelivery, IosDeviceServiceFailure>;

    /// The device answers neither success nor failure: confirm by listing the apps.
    async fn uninstall_app(&self, bundle_identifier: &str) -> Result<(), IosDeviceServiceFailure>;

    /// Installs the already signed `.ipa` file or `.app` folder at `url` (upload, then install). The
    /// device's own refusal (signature, profile, device not listed) is `Refused` with its text.
    async fn install_app(&self, url: &Path) -> Result<(), IosDeviceServiceFailure>;

    /// One installed app's details (schemes, entitlements, sizes); an app that is not installed is
    /// `Refused`.
    async fn app_details(&self, bundle_identifier: &str) -> Result<IosDeviceAppDetails, IosDeviceServiceFailure>;

    /// The icon rendered at `side` x `side` points (1...1024).
    async fn app_icon(&self, bundle_identifier: &str, side: i64) -> Result<IosDeviceAppIcon, IosDeviceServiceFailure>;

    async fn list_files(
        &self,
        domain: &IosDeviceFileDomain,
        path: &str,
    ) -> Result<Vec<String>, IosDeviceServiceFailure>;

    /// Copies one file to `destination` on the Mac; returns its size in bytes. The whole file is read
    /// into memory by the library first.
    async fn pull_file(
        &self,
        domain: &IosDeviceFileDomain,
        path: &str,
        destination: &Path,
    ) -> Result<i64, IosDeviceServiceFailure>;

    /// Watches one process until it ends: `events` receives one `Element` (an
    /// `IosDeviceProcessTermination` as JSON) when it does, then `Ended`. One service connection per
    /// channel and no call timeout; `close()` before the termination delivers nothing. Same rules as
    /// every channel: `events` must not block.
    async fn open_termination_monitor(
        &self,
        pid: u32,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        let _ = (pid, events);
        Err(IosDeviceServiceFailure::Unsupported("This device connection does not watch process termination.".into()))
    }

    /// Observes Darwin notifications by name (1...32 names; for example
    /// `com.apple.mobile.application_installed`): `events` receives one `Element` (an
    /// `IosDeviceNotification` as JSON) per relay. An empty or invalid list is `Rejected`.
    async fn open_notifications(
        &self,
        names: &[String],
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        let _ = (names, events);
        Err(IosDeviceServiceFailure::Unsupported("This device connection does not observe notifications.".into()))
    }

    /// Watches the device's language, region and time zone: `events` receives one `Element`
    /// (`{"name":"language|region|timeZone"}`) per change, whoever made it (the Settings app, a
    /// shell, Trail). Built from the device's syslog, filtered in the library. Same channel rules as
    /// `open_notifications`.
    async fn open_regional_watch(
        &self,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        let _ = events;
        Err(IosDeviceServiceFailure::Unsupported("This device connection does not watch regional changes.".into()))
    }
}

/// The generic CoreDevice primitives, for the formats Trail discovers and encodes itself
/// (`openURL`, the process-termination monitor, VoiceOver). Operations with a typed method in
/// [`IosDeviceServices`] never go through here.
#[async_trait]
pub trait IosCoreDeviceInvoking: Send + Sync {
    /// One invocation on RSD service `service`. `feature` and/or `action` (at least one): both = a
    /// feature with an action identifier, only `feature` = a feature, only `action` = an action
    /// without a feature (the configuration service). `input` and the answer are plists (XML or
    /// binary); dates, UIDs and integers beyond Int64 are refused.
    async fn invoke(
        &self,
        service: &str,
        feature: Option<&str>,
        action: Option<&str>,
        input: &[u8],
    ) -> Result<Vec<u8>, IosDeviceServiceFailure>;

    /// Opens a streaming invocation; `events` is called from the generation's thread until the
    /// channel's `close()` returns, and must not block.
    async fn open_channel(
        &self,
        service: &str,
        feature: &str,
        input: &[u8],
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure>;
}

/// A recording owned by one session. The transport must bind the process incarnation (including
/// the signed app identity) before enabling recording and end the stream when that process exits.
#[derive(Clone, PartialEq, Eq)]
pub struct IosHttpTarget {
    pub application_id: String,
    pub executable: String,
    pub pid: u32,
}

/// Only offered by transports that enforce single-process collection at the source, authorize
/// the developer for this app and can confirm shutdown by recording ID across reconnections.
/// Access to the Instruments hub or a filtered device log does not meet this contract.
#[async_trait]
pub trait IosHttpArchiveService: Send + Sync {
    /// Verify that this developer owns the signed process and can record it in isolation.
    /// This check must not turn recording on.
    async fn authorize(&self, target: &IosHttpTarget) -> Result<(), IosDeviceServiceFailure>;
    async fn start(&self, recording: &str, target: &IosHttpTarget) -> Result<(), IosDeviceServiceFailure>;
    /// Bounded complete HAR entry for this recording. Never mix chunks across entries or sessions.
    async fn next(&self, recording: &str) -> Result<(IosHttpTarget, Vec<u8>), IosDeviceServiceFailure>;
    /// Idempotent, including when start was interrupted. Never stop another client's recording.
    async fn stop(&self, recording: &str) -> Result<(), IosDeviceServiceFailure>;
}
