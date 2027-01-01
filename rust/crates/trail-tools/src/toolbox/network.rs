use super::{ToolProvider, ToolSessionContext, TrailToolbox};
use async_trait::async_trait;
use std::sync::Arc;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_network::{
    NetworkProxyClearResult, NetworkProxyConfiguration, NetworkProxyConfigurationPayload,
    NetworkProxyConfigurationResult, NetworkProxyProbePayload, NetworkProxyProbeRequest, NetworkProxyProbeResult,
};
use trail_session::DeviceSessionAccess;

/// The reader owns the debugger connection. Dropping it detaches immediately.
pub type DebugTrafficReader = std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>>;

#[async_trait]
pub trait DebugNetworkToolProvider: ToolProvider {
    /// A read-only stream bound to the selected application and this Session generation.
    async fn inspect_http(
        &self,
        application_id: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<Arc<dyn trail_network::DebugTraffic>>;
}

/// A passive HTTP reader for an app process. It has no authority to install a
/// certificate, touch proxy settings or open the computer's network.
pub struct AppTrafficSink {
    pub observation: trail_network::NetworkProxyEventOffer,
    pub dropped: trail_network::NetworkProxyDroppedEventSink,
}

/// Dropping the reader ends just this subscription.
pub struct AppTrafficReader {
    pub events: std::pin::Pin<Box<dyn Future<Output = TrailResult<()>> + Send>>,
    pub connectivity: Option<Box<dyn AppConnectivity>>,
}

/// A forced offline state reported to app APIs. Clearing it must never grant
/// network access, change the host's radios or alter the loopback allowlist.
#[async_trait]
pub trait AppConnectivity: Send {
    async fn offline(&mut self, set: Option<bool>) -> TrailResult<bool>;
}

#[async_trait]
pub trait AppTrafficProvider: ToolProvider {
    async fn read_app_traffic(
        &self,
        application_id: &str,
        sink: AppTrafficSink,
        context: &ToolSessionContext,
    ) -> TrailResult<AppTrafficReader>;
}

#[async_trait]
pub trait NetworkToolProvider: ToolProvider {
    /// Read-only traffic from the selected running app.
    async fn debug_traffic(
        &self,
        _app: &str,
        _offer: trail_network::NetworkProxyEventOffer,
        _context: &ToolSessionContext,
    ) -> TrailResult<DebugTrafficReader> {
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "App debugging is unavailable."))
    }

    /// Does first what makes the device drop its connections, so the caller opens its Session again
    /// before configuring. True when they were dropped.
    async fn prepare_network_proxy(&self, _context: &ToolSessionContext) -> TrailResult<bool> {
        Ok(false)
    }

    async fn configure_network_proxy(
        &self,
        request: &NetworkProxyConfiguration,
        context: &ToolSessionContext,
    ) -> TrailResult<NetworkProxyConfigurationPayload>;

    async fn clear_network_proxy(&self, context: &ToolSessionContext) -> TrailResult<()>;

    async fn probe_network_proxy(
        &self,
        request: &NetworkProxyProbeRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<NetworkProxyProbePayload>;
}

impl TrailToolbox {
    pub async fn debug_traffic(
        &self,
        app: &str,
        offer: trail_network::NetworkProxyEventOffer,
        access: &DeviceSessionAccess,
    ) -> TrailResult<DebugTrafficReader> {
        let context = ToolSessionContext::new(access);
        self.network_provider(&context)?.debug_traffic(app, offer, &context).await
    }

    pub async fn inspect_http(
        &self,
        access: &DeviceSessionAccess,
        application_id: &str,
    ) -> TrailResult<Arc<dyn trail_network::DebugTraffic>> {
        let context = ToolSessionContext::new(access);
        let (_, provider) = self.tool::<dyn DebugNetworkToolProvider>(&context, |_| {
            TrailError::new(TrailErrorCode::CapabilityUnavailable, "This device does not support app HTTP diagnostics.")
        })?;
        provider.inspect_http(application_id, &context).await
    }

    pub async fn read_app_traffic(
        &self,
        application_id: &str,
        sink: AppTrafficSink,
        access: &DeviceSessionAccess,
    ) -> TrailResult<AppTrafficReader> {
        let context = ToolSessionContext::new(access);
        let (_, provider) = self.tool::<dyn AppTrafficProvider>(&context, |base| {
            TrailError::new(TrailErrorCode::CapabilityUnavailable, "This provider cannot read app traffic.")
                .detail("providerId", base.provider_id())
                .detail("capability", "network")
        })?;
        provider.read_app_traffic(application_id, sink, &context).await
    }

    pub async fn prepare_network_proxy(&self, access: &DeviceSessionAccess) -> TrailResult<bool> {
        let context = ToolSessionContext::new(access);
        self.network_provider(&context)?.prepare_network_proxy(&context).await
    }

    pub async fn configure_network_proxy(
        &self,
        request: &NetworkProxyConfiguration,
        access: &DeviceSessionAccess,
    ) -> TrailResult<NetworkProxyConfigurationResult> {
        let context = ToolSessionContext::new(access);
        let payload = self.network_provider(&context)?.configure_network_proxy(request, &context).await?;
        Ok(NetworkProxyConfigurationResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            proxy: payload.proxy,
            mechanism: payload.mechanism,
            ca_installed: payload.ca_installed,
            requires_relaunch: payload.requires_relaunch,
        })
    }

    pub async fn clear_network_proxy(&self, access: &DeviceSessionAccess) -> TrailResult<NetworkProxyClearResult> {
        let context = ToolSessionContext::new(access);
        self.network_provider(&context)?.clear_network_proxy(&context).await?;
        Ok(NetworkProxyClearResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            cleared: true,
        })
    }

    pub async fn probe_network_proxy(
        &self,
        request: &NetworkProxyProbeRequest,
        access: &DeviceSessionAccess,
    ) -> TrailResult<NetworkProxyProbeResult> {
        let context = ToolSessionContext::new(access);
        let payload = self.network_provider(&context)?.probe_network_proxy(request, &context).await?;
        Ok(NetworkProxyProbeResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            verified: payload.verified,
            traffic_id: payload.traffic_id,
            process_id: payload.process_id,
            reason: payload.reason,
        })
    }

    fn network_provider(&self, context: &ToolSessionContext) -> TrailResult<Arc<dyn NetworkToolProvider>> {
        let (_, provider) = self.tool::<dyn NetworkToolProvider>(context, |base| {
            TrailError::new(TrailErrorCode::CapabilityUnavailable, "The Tool provider does not implement Network.")
                .detail("providerId", base.provider_id())
                .detail("capability", "network")
        })?;
        Ok(provider)
    }
}
