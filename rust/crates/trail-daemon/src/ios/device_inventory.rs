//! The iOS devices a selector may choose among.

use std::collections::HashSet;
use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{DeviceId, DevicePlatform};
use trail_daemon_services::ForeignDeviceInventory;
use trail_device::DeviceDescriptor;
use trail_ios::{IosInventory, IosProviderCall};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "ios-provider");

pub(super) struct SelectableIosDevices {
    pub inventory: Arc<IosInventory>,
}

#[async_trait]
impl ForeignDeviceInventory for SelectableIosDevices {
    fn platform(&self) -> DevicePlatform {
        DevicePlatform::Ios
    }

    fn current(&self) -> Option<Vec<DeviceDescriptor>> {
        self.inventory.latest().map(|list| IosInventory::descriptors(&list))
    }

    async fn refresh(&self) -> Vec<DeviceDescriptor> {
        match self.inventory.refresh(&IosProviderCall::default()).await {
            Ok(list) => IosInventory::descriptors(&list),
            Err(error) => {
                LOG.warning("The iOS devices could not be listed", &[("error", LogValue::error(&error))]);
                Vec::new()
            }
        }
    }

    fn in_use(&self) -> HashSet<DeviceId> {
        self.inventory.latest().map(|list| IosInventory::in_use(&list)).unwrap_or_default()
    }
}
