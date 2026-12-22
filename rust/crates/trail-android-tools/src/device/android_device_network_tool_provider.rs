//! A physical Android phone has no network interception: Android's proxy setting is global, so every
//! app on the phone would lose HTTPS while Trail intercepts. Every operation says so, before any adb
//! call; nothing is written to the device or to a restore ledger.

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::{DiagnosticField, PhysicalDeviceDiagnostic};
use trail_network::{
    NetworkProxyConfiguration, NetworkProxyConfigurationPayload, NetworkProxyProbePayload, NetworkProxyProbeRequest,
};
use trail_tools::{
    NetworkToolProvider, ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus, ToolOperationAvailability,
    ToolSessionContext,
};

use super::AndroidDeviceToolsProvider;

pub const NETWORK_UNSUPPORTED_MESSAGE: &str = "Network interception isn’t available on a physical Android device. \
     Android’s proxy setting applies to every app on the phone, so HTTPS would stop working in all of them while it \
     runs.";

fn unsupported() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, NETWORK_UNSUPPORTED_MESSAGE)
        .detail("reason", PhysicalDeviceDiagnostic::PhysicalUnsupported.as_str())
        .detail("capability", ToolCapabilityId::Network.as_str())
}

#[async_trait]
impl NetworkToolProvider for AndroidDeviceToolsProvider {
    async fn configure_network_proxy(
        &self,
        _request: &NetworkProxyConfiguration,
        context: &ToolSessionContext,
    ) -> TrailResult<NetworkProxyConfigurationPayload> {
        self.validate(context)?;
        Err(unsupported())
    }

    async fn clear_network_proxy(&self, context: &ToolSessionContext) -> TrailResult<()> {
        self.validate(context)?;
        Err(unsupported())
    }

    async fn probe_network_proxy(
        &self,
        _request: &NetworkProxyProbeRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<NetworkProxyProbePayload> {
        self.validate(context)?;
        Err(unsupported())
    }
}

impl AndroidDeviceToolsProvider {
    pub(super) fn network_unsupported_capability(&self) -> ToolCapabilityAvailability {
        let diagnostic = PhysicalDeviceDiagnostic::PhysicalUnsupported.diagnostic_with_message(
            NETWORK_UNSUPPORTED_MESSAGE,
            vec![DiagnosticField::new("capability", ToolCapabilityId::Network.as_str())],
        );
        let status = ToolCapabilityStatus::Unavailable;
        let operations = ["clear", "configure", "probe"]
            .map(|id| ToolOperationAvailability::new(id, status, Some(diagnostic.clone())));
        ToolCapabilityAvailability::new(ToolCapabilityId::Network, status, operations.to_vec(), Some(diagnostic))
    }
}
