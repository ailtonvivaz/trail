//! The Tool provider of a physical iPhone. Each domain implements its trait in its own module; the
//! capabilities listed here are only those with code in this build.
//!
//! It reaches the device through the Session's connection, never through a second transport, and
//! never unlocks the device. Policy (confirmation, target gating) lives in the providers of the
//! domains that need it.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::SystemTime;

use async_trait::async_trait;
use trail_base::{Capabilities, CapabilityRequest, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::{LogArchiveExportToolProvider, LogsToolProvider, PerformanceToolProvider};
use trail_ios_device_diagnostics::{IosDeviceDiagnosticsClock, IosDeviceDiagnosticsProvider};
use trail_location::LocationToolProvider;
use trail_logging::{Area, Logger};
use trail_react_native::{HostMetroPorts, ReactNativeToolProvider};
use trail_tools::{
    AccessibilityToolProvider, ClipboardChangeObserving, ClipboardToolProvider, RegionalToolProvider,
    ScreenReaderSpeechChangeObserving, ScreenReaderToolProvider, ToolCapabilityAvailability, ToolProvider,
    ToolSessionContext,
};

pub(crate) static SCREEN_READER_LOG: Logger = Logger::new(Area::Ios, "screen-reader");
pub(crate) static REGIONAL_LOG: Logger = Logger::new(Area::Ios, "device-regional");

#[derive(Clone)]
pub struct IosDeviceToolsProvider {
    /// The logs, crashes and performance of the device.
    pub diagnostics: IosDeviceDiagnosticsProvider,
    pub(crate) archives: crate::network::Archives,
    pub(crate) host_metro_ports: HostMetroPorts,
    pub(crate) now: IosDeviceDiagnosticsClock,
}

impl IosDeviceToolsProvider {
    pub const PROVIDER_ID: &str = IosDeviceDiagnosticsProvider::PROVIDER_ID;

    pub fn new(crash_reports_directory: impl Into<PathBuf>) -> Self {
        Self::with_diagnostics(IosDeviceDiagnosticsProvider::new(crash_reports_directory))
    }

    /// A provider whose logs, crashes and performance were configured by the caller.
    pub fn with_diagnostics(diagnostics: IosDeviceDiagnosticsProvider) -> Self {
        Self {
            diagnostics,
            archives: Default::default(),
            host_metro_ports: HostMetroPorts::default(),
            now: Arc::new(SystemTime::now),
        }
    }

    /// The clock of the device time and of the diagnostics.
    pub fn with_clock(mut self, now: IosDeviceDiagnosticsClock) -> Self {
        self.diagnostics = self.diagnostics.with_clock(now.clone());
        self.now = now;
        self
    }

    pub(crate) fn require_ios_device(&self, context: &ToolSessionContext) -> TrailResult<()> {
        let device = context.device_id();
        if device.namespace() != DeviceNamespace::IosDevice {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The physical iOS device Tools provider cannot serve this device namespace.",
            )
            .detail("providerId", Self::PROVIDER_ID)
            .detail("expectedNamespace", DeviceNamespace::IosDevice.as_str())
            .detail("actualNamespace", device.namespace().as_str())
            .detail("deviceId", device.as_str())
            .detail("sessionId", context.session_id()));
        }
        Ok(())
    }
}

impl Capabilities for IosDeviceToolsProvider {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn LogsToolProvider<ToolSessionContext>>(|| Arc::new(self.diagnostics.clone()));
        request.offer::<dyn LogArchiveExportToolProvider<ToolSessionContext>>(|| Arc::new(self.diagnostics.clone()));
        request.offer::<dyn PerformanceToolProvider<ToolSessionContext>>(|| Arc::new(self.diagnostics.clone()));
        request.offer::<dyn LocationToolProvider>(|| self.clone());
        request.offer::<dyn ClipboardToolProvider>(|| self.clone());
        request.offer::<dyn ClipboardChangeObserving>(|| self.clone());
        request.offer::<dyn RegionalToolProvider>(|| self.clone());
        request.offer::<dyn AccessibilityToolProvider>(|| self.clone());
        request.offer::<dyn ScreenReaderToolProvider>(|| self.clone());
        request.offer::<dyn ScreenReaderSpeechChangeObserving>(|| self.clone());
        request.offer::<dyn trail_tools::DebugNetworkToolProvider>(|| self.clone());
        request.offer::<dyn ReactNativeToolProvider>(|| self.clone());
    }
}

#[async_trait]
impl ToolProvider for IosDeviceToolsProvider {
    fn provider_id(&self) -> &str {
        Self::PROVIDER_ID
    }

    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosDevice
    }

    async fn capabilities(&self, context: &ToolSessionContext) -> TrailResult<Vec<ToolCapabilityAvailability>> {
        self.require_ios_device(context)?;
        let state = self.state_capabilities(context).await;
        let mut catalog = IosDeviceDiagnosticsProvider::capabilities().to_vec();
        catalog.extend(state);
        catalog.push(crate::network::capability(self.can_inspect_http(context).await));
        Ok(catalog)
    }
}
