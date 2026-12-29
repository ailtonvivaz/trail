//! The Emulator provider's network tool and its catalog entry.

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_network::{
    NetworkProxyConfiguration, NetworkProxyConfigurationPayload, NetworkProxyProbePayload, NetworkProxyProbeRequest,
};
use trail_tools::{
    NetworkToolProvider, ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus, ToolOperationAvailability,
    ToolSessionContext,
};

use super::{AndroidNetworkCoordinator, AndroidNetworkOwnerIdentity};
use crate::emulator::AndroidEmulatorToolsProvider;

#[async_trait]
impl NetworkToolProvider for AndroidEmulatorToolsProvider {
    async fn debug_traffic(
        &self,
        app: &str,
        offer: trail_network::NetworkProxyEventOffer,
        context: &ToolSessionContext,
    ) -> TrailResult<trail_tools::DebugTrafficReader> {
        self.observe_http(app, offer, context).await
    }

    async fn prepare_network_proxy(&self, context: &ToolSessionContext) -> TrailResult<bool> {
        self.validate(context)?;
        let coordinator = self.require_network_coordinator(context)?;
        let instance = self.require_instance(context).await?;
        coordinator.prepare(&instance).await
    }

    async fn configure_network_proxy(
        &self,
        request: &NetworkProxyConfiguration,
        context: &ToolSessionContext,
    ) -> TrailResult<NetworkProxyConfigurationPayload> {
        self.validate(context)?;
        let coordinator = self.require_network_coordinator(context)?;
        let instance = self.require_instance(context).await?;
        let confirm = self.confirm_instance(&instance, context);
        coordinator.configure(&instance, network_owner(context), request, confirm).await
    }

    async fn clear_network_proxy(&self, context: &ToolSessionContext) -> TrailResult<()> {
        self.validate(context)?;
        let coordinator = self.require_network_coordinator(context)?;
        let instance = self.require_instance(context).await?;
        let confirm = self.confirm_instance(&instance, context);
        coordinator.clear(&instance, network_owner(context), confirm).await
    }

    async fn probe_network_proxy(
        &self,
        request: &NetworkProxyProbeRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<NetworkProxyProbePayload> {
        self.validate(context)?;
        let coordinator = self.require_network_coordinator(context)?;
        let instance = self.require_instance(context).await?;
        let confirm = self.confirm_instance(&instance, context);
        coordinator.probe(&instance, network_owner(context), request, confirm).await
    }
}

fn network_owner(context: &ToolSessionContext) -> AndroidNetworkOwnerIdentity {
    AndroidNetworkOwnerIdentity::new(context.session_id(), context.generation())
}

impl AndroidEmulatorToolsProvider {
    fn require_network_coordinator(&self, context: &ToolSessionContext) -> TrailResult<&AndroidNetworkCoordinator> {
        self.platform.network.as_deref().ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Android Network is unavailable because Android host tooling could not be resolved.",
            )
            .detail("providerId", self.id())
            .detail("deviceId", context.device_id().as_str())
            .detail("capability", ToolCapabilityId::Network.as_str())
            .cause(TrailErrorCode::HostTransportUnavailable)
        })
    }

    pub(crate) fn network_capability(&self) -> ToolCapabilityAvailability {
        let available = self.platform.network.is_some();
        let operations = ["clear", "configure", "probe"]
            .into_iter()
            .map(|operation| {
                let (status, diagnostic) = if !available {
                    let diagnostic = self.network_unavailable_diagnostic(Some(operation));
                    (ToolCapabilityStatus::Unavailable, Some(diagnostic))
                } else if operation == "configure" {
                    let diagnostic = self.network_configure_conditional_diagnostic();
                    (ToolCapabilityStatus::Degraded, Some(diagnostic))
                } else {
                    (ToolCapabilityStatus::Ready, None)
                };
                ToolOperationAvailability::new(operation, status, diagnostic)
            })
            .collect();
        let (status, diagnostic) = if available {
            (ToolCapabilityStatus::Degraded, self.network_boot_scoped_ca_diagnostic())
        } else {
            (ToolCapabilityStatus::Unavailable, self.network_unavailable_diagnostic(None))
        };
        ToolCapabilityAvailability::new(ToolCapabilityId::Network, status, operations, Some(diagnostic))
    }

    fn network_fields(&self) -> Vec<DiagnosticField> {
        vec![
            DiagnosticField::new("providerId", self.id()),
            DiagnosticField::new("capability", ToolCapabilityId::Network.as_str()),
        ]
    }

    fn network_unavailable_diagnostic(&self, operation: Option<&str>) -> SafeDiagnostic {
        let host = self.host_tool_diagnostic.as_ref();
        let mut fields = host.map(|diagnostic| diagnostic.fields.clone()).unwrap_or_default();
        fields.extend(self.network_fields());
        if let Some(operation) = operation {
            fields.push(DiagnosticField::new("operation", operation));
        }
        SafeDiagnostic::new(
            host.map_or("android_network_host_tools_unavailable", |diagnostic| diagnostic.code.as_str()),
            host.map_or("Android host tooling is unavailable for Network operations.", |diagnostic| {
                diagnostic.message.as_str()
            }),
            fields,
        )
    }

    fn network_boot_scoped_ca_diagnostic(&self) -> SafeDiagnostic {
        let mut fields = self.network_fields();
        fields.push(DiagnosticField::new("lifecycle", "emulator-boot"));
        SafeDiagnostic::new(
            "android_network_ca_boot_scoped",
            "Android Network clear removes the global proxy and Session ownership; an installed CA bind mount \
             remains inert until the emulator boot ends.",
            fields,
        )
    }

    fn network_configure_conditional_diagnostic(&self) -> SafeDiagnostic {
        let mut fields = self.network_fields();
        fields.push(DiagnosticField::new("operation", "configure"));
        SafeDiagnostic::new(
            "android_network_ca_support_conditional",
            "Android proxy configuration is ready; HTTPS CA injection additionally requires a rootable non-Play \
             system image with a live zygote namespace.",
            fields,
        )
    }
}
