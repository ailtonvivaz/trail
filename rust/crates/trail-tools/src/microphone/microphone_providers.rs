//! One microphone provider per device namespace, behind the single provider the controller uses.

use std::collections::HashMap;
use std::sync::Arc;

use async_trait::async_trait;
use tokio_util::sync::CancellationToken;
use trail_base::{DeviceId, DeviceNamespace, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_session::DeviceSessionAccess;

use super::{
    HostMicrophoneRecording, MicrophoneEventSink, MicrophoneInput, MicrophoneProvider, MicrophoneSelection,
};

/// A namespace without a provider supports no source.
pub struct MicrophoneProviders {
    providers: HashMap<DeviceNamespace, Arc<dyn MicrophoneProvider>>,
    host: Option<Arc<dyn MicrophoneProvider>>,
}

impl MicrophoneProviders {
    /// `host` answers `permission`, the Mac's microphone authorization; it is usually the provider
    /// that can open the Mac's input.
    pub fn new(
        providers: impl IntoIterator<Item = (DeviceNamespace, Arc<dyn MicrophoneProvider>)>,
        host: Option<Arc<dyn MicrophoneProvider>>,
    ) -> Self {
        Self { providers: providers.into_iter().collect(), host }
    }

    fn of(&self, device_id: &DeviceId) -> Option<&Arc<dyn MicrophoneProvider>> {
        self.providers.get(&device_id.namespace())
    }
}

const UNAVAILABLE: &str = "unavailable";

#[async_trait]
impl MicrophoneProvider for MicrophoneProviders {
    fn permission(&self) -> String {
        self.host.as_ref().map_or_else(|| UNAVAILABLE.to_owned(), |host| host.permission())
    }

    fn permission_for(&self, device_id: &DeviceId) -> String {
        self.of(device_id).map_or_else(|| UNAVAILABLE.to_owned(), |provider| provider.permission_for(device_id))
    }

    fn supported_sources(&self, device_id: &DeviceId) -> Vec<String> {
        self.of(device_id).map(|provider| provider.supported_sources(device_id)).unwrap_or_default()
    }

    fn unsupported_reason(&self, device_id: &DeviceId) -> Option<String> {
        self.of(device_id)?.unsupported_reason(device_id)
    }

    fn host_inputs(&self) -> Vec<MicrophoneInput> {
        self.host.as_ref().map(|host| host.host_inputs()).unwrap_or_default()
    }

    fn default_host_input(&self) -> Option<String> {
        self.host.as_ref()?.default_host_input()
    }

    fn host_input_changes(&self) -> Option<EventStream<()>> {
        self.host.as_ref()?.host_input_changes()
    }

    fn monitor_host_input(
        &self,
        input: Option<&str>,
        on_level: Arc<dyn Fn(f64) + Send + Sync>,
        on_failure: Arc<dyn Fn() + Send + Sync>,
    ) -> TrailResult<Option<Box<dyn HostMicrophoneRecording>>> {
        match &self.host {
            Some(host) => host.monitor_host_input(input, on_level, on_failure),
            None => Ok(None),
        }
    }

    async fn set(
        &self,
        selection: &MicrophoneSelection,
        access: &DeviceSessionAccess,
        cancelled: &CancellationToken,
        on_event: MicrophoneEventSink,
    ) -> TrailResult<()> {
        let Some(provider) = self.of(access.device_id()) else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Microphone simulation is unavailable on this device.",
            ));
        };
        provider.set(selection, access, cancelled, on_event).await
    }

    async fn stop(&self, device_id: &DeviceId) -> TrailResult<()> {
        match self.of(device_id) {
            Some(provider) => provider.stop(device_id).await,
            None => Ok(()),
        }
    }

    async fn discard(&self, device_id: &DeviceId) {
        if let Some(provider) = self.of(device_id) {
            provider.discard(device_id).await;
        }
    }
}
