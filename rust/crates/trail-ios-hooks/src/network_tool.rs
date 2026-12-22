use async_trait::async_trait;
use trail_base::{DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_network::{
    NetworkProxyConfiguration, NetworkProxyConfigurationPayload, NetworkProxyProbePayload, NetworkProxyProbeRequest,
};
use trail_tools::{
    NetworkToolProvider, ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus, ToolOperationAvailability,
    ToolProvider, ToolSessionContext,
};

use crate::hooks_coordinator::IosSimulatorHooksCoordinator;
use crate::hooks_operations::NetworkActivationRequest;
use crate::hooks_paths::HookOwnerIdentity;
use crate::{IOS_SIMULATOR_TOOLS_PROVIDER_ID, hooks_unavailable_diagnostic};

/// The network capability of the iOS Simulator tools.
pub fn ios_simulator_network_capability(hooks_ready: bool) -> ToolCapabilityAvailability {
    let status = if hooks_ready { ToolCapabilityStatus::Ready } else { ToolCapabilityStatus::Unavailable };
    let operations = ["clear", "configure", "probe"]
        .into_iter()
        .map(|operation| {
            let diagnostic = (!hooks_ready).then(|| network_unavailable_diagnostic(Some(operation)));
            ToolOperationAvailability::new(operation, status, diagnostic)
        })
        .collect();
    let diagnostic = (!hooks_ready).then(|| network_unavailable_diagnostic(None));
    ToolCapabilityAvailability::new(ToolCapabilityId::Network, status, operations, diagnostic)
}

fn network_unavailable_diagnostic(operation: Option<&str>) -> SafeDiagnostic {
    let fields: Vec<DiagnosticField> = Vec::new();
    hooks_unavailable_diagnostic(ToolCapabilityId::Network, operation, fields)
}

/// Network capture of an iOS Simulator app through the injected hooks.
#[derive(Clone)]
pub struct IosSimulatorNetworkTool {
    hooks: IosSimulatorHooksCoordinator,
}

impl IosSimulatorNetworkTool {
    pub fn new(hooks: IosSimulatorHooksCoordinator) -> Self {
        Self { hooks }
    }

    fn require_context(context: &ToolSessionContext) -> TrailResult<HookOwnerIdentity> {
        if context.device_id().namespace() != DeviceNamespace::IosSimulator {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Network hooks require an iOS Simulator Session.",
            )
            .detail("deviceId", context.device_id().as_str()));
        }
        Ok(HookOwnerIdentity::new(context.session_id(), context.generation()))
    }
}

#[async_trait]
impl ToolProvider for IosSimulatorNetworkTool {
    fn provider_id(&self) -> &str {
        IOS_SIMULATOR_TOOLS_PROVIDER_ID
    }

    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosSimulator
    }

    async fn capabilities(&self, _context: &ToolSessionContext) -> TrailResult<Vec<ToolCapabilityAvailability>> {
        Ok(vec![ios_simulator_network_capability(self.hooks.hook_binary_is_available().await)])
    }
}

impl trail_base::Capabilities for IosSimulatorNetworkTool {
    fn offer_capabilities(self: std::sync::Arc<Self>, request: &mut trail_base::CapabilityRequest) {
        request.offer::<dyn NetworkToolProvider>(|| self.clone());
    }
}

#[async_trait]
impl NetworkToolProvider for IosSimulatorNetworkTool {
    async fn configure_network_proxy(
        &self,
        request: &NetworkProxyConfiguration,
        context: &ToolSessionContext,
    ) -> TrailResult<NetworkProxyConfigurationPayload> {
        let owner = Self::require_context(context)?;
        let activation = self
            .hooks
            .activate_network(
                context.device_id().native_identifier(),
                &owner,
                NetworkActivationRequest {
                    host: &request.host,
                    port: request.port,
                    traffic_id: &request.traffic_id,
                    application_id: &request.application_id,
                    ca_certificate_path: request.ca_certificate_path.as_deref(),
                },
            )
            .await?;
        Ok(NetworkProxyConfigurationPayload {
            proxy: activation.proxy,
            mechanism: "dyld-hooks".to_owned(),
            ca_installed: activation.ca_installed,
            requires_relaunch: true,
        })
    }

    async fn clear_network_proxy(&self, context: &ToolSessionContext) -> TrailResult<()> {
        let owner = Self::require_context(context)?;
        self.hooks.deactivate_network(context.device_id().native_identifier(), &owner).await
    }

    async fn probe_network_proxy(
        &self,
        request: &NetworkProxyProbeRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<NetworkProxyProbePayload> {
        let owner = Self::require_context(context)?;
        let probe = self
            .hooks
            .probe_network(
                context.device_id().native_identifier(),
                Some(&owner),
                &request.traffic_id,
                &request.application_id,
            )
            .await?;
        Ok(NetworkProxyProbePayload {
            verified: probe.verified,
            traffic_id: probe.traffic_id,
            process_id: probe.process_id,
            reason: probe.reason.map(str::to_owned),
        })
    }
}
