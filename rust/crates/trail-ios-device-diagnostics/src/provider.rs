//! The logs, crashes and performance tools of a physical iPhone or iPad.
//!
//! They reach the device through the Session's connection, never through a second transport, and
//! never unlock the device.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::SystemTime;

use trail_base::{DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_tools::{
    ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus, ToolOperationAvailability, ToolSessionContext,
};

use crate::{HostLogArchiveReader, IosDeviceCrashConfiguration, IosDeviceLogArchiveReading, IosDeviceToolsPolicy};

/// The wall clock the log ring and the crash watch stamp with.
pub type IosDeviceDiagnosticsClock = Arc<dyn Fn() -> SystemTime + Send + Sync>;

#[derive(Clone)]
pub struct IosDeviceDiagnosticsProvider {
    pub(crate) policy: IosDeviceToolsPolicy,
    pub(crate) archive_reader: Arc<dyn IosDeviceLogArchiveReading>,
    pub(crate) now: IosDeviceDiagnosticsClock,
    pub(crate) crashes: IosDeviceCrashConfiguration,
}

impl IosDeviceDiagnosticsProvider {
    pub const PROVIDER_ID: &'static str = "ios-device-tools";

    /// `crash_reports_directory` is `<data>/ios-device-crashes`: the pulled reports and the history
    /// cursors.
    pub fn new(crash_reports_directory: impl Into<PathBuf>) -> Self {
        Self {
            policy: IosDeviceToolsPolicy::default(),
            archive_reader: Arc::new(HostLogArchiveReader::default()),
            now: Arc::new(SystemTime::now),
            crashes: IosDeviceCrashConfiguration::new(crash_reports_directory),
        }
    }

    #[must_use]
    pub fn with_policy(mut self, policy: IosDeviceToolsPolicy) -> Self {
        self.policy = policy;
        self
    }

    #[must_use]
    pub fn with_archive_reader(mut self, reader: Arc<dyn IosDeviceLogArchiveReading>) -> Self {
        self.archive_reader = reader;
        self
    }

    #[must_use]
    pub fn with_crash_configuration(mut self, crashes: IosDeviceCrashConfiguration) -> Self {
        self.crashes = crashes;
        self
    }

    #[must_use]
    pub fn with_clock(mut self, now: IosDeviceDiagnosticsClock) -> Self {
        self.now = now;
        self
    }

    pub(crate) fn require_ios_device(&self, context: &ToolSessionContext) -> TrailResult<()> {
        let actual = context.device_id().namespace();
        if actual == DeviceNamespace::IosDevice {
            return Ok(());
        }
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The physical iOS device Tools provider cannot serve this device namespace.",
        )
        .detail("providerId", Self::PROVIDER_ID)
        .detail("expectedNamespace", DeviceNamespace::IosDevice.as_str())
        .detail("actualNamespace", actual.as_str())
        .detail("deviceId", context.device_id().as_str())
        .detail("sessionId", context.session_id()))
    }

    /// The catalog entry of the logs; performance is reported with the device-state capabilities,
    /// which depend on the services the device lists.
    pub fn capabilities() -> [ToolCapabilityAvailability; 1] {
        let operations = ["backfill", "follow", "export"]
            .map(|operation| ToolOperationAvailability::new(operation, ToolCapabilityStatus::Ready, None))
            .into();
        [ToolCapabilityAvailability::new(ToolCapabilityId::Logs, ToolCapabilityStatus::Ready, operations, None)]
    }
}
