//! Physical Android devices support per-app debugging. Device-wide proxy operations stay disabled.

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

pub const NETWORK_UNSUPPORTED_MESSAGE: &str =
    "The Android proxy affects every app. Start network inspection on a running debug build instead.";

fn unsupported() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, NETWORK_UNSUPPORTED_MESSAGE)
        .detail("reason", PhysicalDeviceDiagnostic::PhysicalUnsupported.as_str())
        .detail("capability", ToolCapabilityId::Network.as_str())
}

#[async_trait]
impl NetworkToolProvider for AndroidDeviceToolsProvider {
    async fn debug_traffic(
        &self,
        app: &str,
        offer: trail_network::NetworkProxyEventOffer,
        context: &ToolSessionContext,
    ) -> TrailResult<trail_tools::DebugTrafficReader> {
        self.observe_http(app, offer, context).await
    }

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
    pub(super) fn network_capability(&self) -> ToolCapabilityAvailability {
        let diagnostic = PhysicalDeviceDiagnostic::PhysicalUnsupported.diagnostic_with_message(
            NETWORK_UNSUPPORTED_MESSAGE,
            vec![DiagnosticField::new("capability", ToolCapabilityId::Network.as_str())],
        );
        let status = ToolCapabilityStatus::Unavailable;
        let operations = ["clear", "configure", "probe"]
            .map(|id| ToolOperationAvailability::new(id, status, Some(diagnostic.clone())));
        let mut operations = operations.to_vec();
        let available = self.adb_executable_path.is_some();
        let status = if available { ToolCapabilityStatus::Ready } else { ToolCapabilityStatus::Unavailable };
        let diagnostic = self.host_tool_diagnostic.clone().filter(|_| !available);
        operations.push(ToolOperationAvailability::new("inspect", status, diagnostic.clone()));
        ToolCapabilityAvailability::new(ToolCapabilityId::Network, status, operations, diagnostic)
    }
}
