mod device_discovery;
mod device_fold;
mod device_lifecycle;
mod device_restore;
mod host_platform_configuration;
mod host_readiness_physical;
mod known_devices;
mod physical_device_identity;
mod physical_device_pairing;
mod platform_setup_contract;
mod session_values;
mod simulator_profile_config;

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{Capabilities, TrailError, TrailResult};

use crate::{DeviceDescriptor, DeviceDiscoveryProvider, HostPlatformConfiguration};

/// A discovery provider that answers what it was built with.
struct Provider {
    adapter_id: &'static str,
    configuration: HostPlatformConfiguration,
    answer: TrailResult<Vec<DeviceDescriptor>>,
}

impl Provider {
    fn listing(
        adapter_id: &'static str,
        devices: Vec<DeviceDescriptor>,
    ) -> Arc<dyn DeviceDiscoveryProvider> {
        Arc::new(Self {
            adapter_id,
            configuration: HostPlatformConfiguration::Configured,
            answer: Ok(devices),
        })
    }

    fn failing(adapter_id: &'static str, error: TrailError) -> Arc<dyn DeviceDiscoveryProvider> {
        Arc::new(Self {
            adapter_id,
            configuration: HostPlatformConfiguration::Configured,
            answer: Err(error),
        })
    }
}

impl Capabilities for Provider {}

#[async_trait]
impl DeviceDiscoveryProvider for Provider {
    fn adapter_id(&self) -> String {
        self.adapter_id.to_owned()
    }

    async fn host_platform_configuration(&self) -> HostPlatformConfiguration {
        self.configuration.clone()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        assert!(
            self.configuration == HostPlatformConfiguration::Configured,
            "a not-configured provider must not be asked to discover"
        );
        self.answer.clone()
    }
}
