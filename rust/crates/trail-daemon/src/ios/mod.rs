//! iOS devices in this daemon: their provider process drives them, and every answer about them
//! goes out through the daemon's own routes. No client talks to the provider.

mod device_inventory;
mod operations;
mod topics;

use std::sync::Arc;

use async_trait::async_trait;
use trail_daemon_application::{DaemonApplication, DaemonFeature};
use trail_daemon_services::ForeignDeviceInventory;
use trail_ios::{IosInventory, IosProvider};

pub use operations::IosOperations;

use crate::observations::ObservationTopicRegistry;
use crate::transport::DaemonOperations;

/// The provider and what this daemon knows of its devices.
#[derive(Clone)]
pub struct IosDevices {
    inventory: Arc<IosInventory>,
}

impl IosDevices {
    pub fn new(provider: Arc<IosProvider>) -> Self {
        Self { inventory: Arc::new(IosInventory::new(provider)) }
    }

    /// What a selector may choose among.
    pub fn selectable(&self) -> Arc<dyn ForeignDeviceInventory> {
        Arc::new(device_inventory::SelectableIosDevices { inventory: self.inventory.clone() })
    }

    /// Stops the provider with the daemon.
    pub fn feature(&self) -> Arc<dyn DaemonFeature> {
        Arc::new(ProviderShutdown { provider: self.inventory.provider().clone() })
    }

    /// `own` for the devices of this process, the provider for the others.
    pub fn operations(
        &self,
        own: Arc<dyn DaemonOperations>,
        application: Arc<DaemonApplication>,
    ) -> Arc<dyn DaemonOperations> {
        Arc::new(IosOperations::new(own, application, self.inventory.clone()))
    }

    /// `own` with the provider's part in every topic it has one in.
    pub fn topics(&self, own: &ObservationTopicRegistry) -> ObservationTopicRegistry {
        topics::with_ios(own, self.inventory.provider())
    }
}

struct ProviderShutdown {
    provider: Arc<IosProvider>,
}

#[async_trait]
impl DaemonFeature for ProviderShutdown {
    async fn shutdown(&self) {
        self.provider.stop().await;
    }
}
