use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_device::DeviceDescriptor;
use trail_ios_toolchain::{IosSimulatorConfiguration, SharedCommandExecutor, SimulatorCommand};
use trail_logging::{Area, LogValue, Logger};
use trail_react_native::{
    HostMetroPorts, MetroEndpoint, ReactNativeAppleDevServer, ReactNativeDeviceIdentity, ReactNativePlatform,
    ReactNativeSessionAccess, ReactNativeToolProvider,
};

use crate::IOS_SIMULATOR_TOOLS_PROVIDER_ID;

static LOG: Logger = Logger::new(Area::Ios, "react-native");

/// Where a React Native app on an iOS Simulator finds its Metro.
#[derive(Clone)]
pub struct IosSimulatorReactNativeTool {
    configuration: IosSimulatorConfiguration,
    command_executor: SharedCommandExecutor,
    container_timeout: Duration,
    metro_ports: HostMetroPorts,
}

impl IosSimulatorReactNativeTool {
    pub fn new(configuration: IosSimulatorConfiguration, command_executor: SharedCommandExecutor) -> Self {
        Self {
            configuration,
            command_executor,
            container_timeout: Duration::from_secs(5),
            metro_ports: HostMetroPorts::default(),
        }
    }

    #[must_use]
    pub fn container_timeout(mut self, timeout: Duration) -> Self {
        self.container_timeout = timeout;
        self
    }

    #[must_use]
    pub fn metro_ports(mut self, ports: HostMetroPorts) -> Self {
        self.metro_ports = ports;
        self
    }

    async fn application_dev_server_port(&self, application_id: &str, native_identifier: &str) -> Option<u16> {
        let command = SimulatorCommand::new(
            self.configuration.xcrun_path.clone(),
            ["simctl", "get_app_container", native_identifier, application_id, "data"],
        )
        .output_limit_bytes(64 * 1_024);
        let timeout = self.container_timeout.max(Duration::from_nanos(1));
        let result = match self.command_executor.run(command, timeout).await {
            Ok(result) => result,
            Err(error) => {
                not_read(application_id, &error.to_string());
                return None;
            }
        };
        let container = result.standard_output.trim();
        if !result.termination.succeeded() || !container.starts_with('/') || container.contains('\n') {
            let error_prefix: String = result.standard_error.chars().take(200).collect();
            LOG.debug(
                "No data container for the React Native dev server",
                &[("app", LogValue::private(application_id)), ("stderr", LogValue::private(error_prefix))],
            );
            return None;
        }
        let preferences = std::path::Path::new(container).join(format!("Library/Preferences/{application_id}.plist"));
        if !preferences.exists() {
            return None;
        }
        match std::fs::read(&preferences) {
            Ok(data) => ReactNativeAppleDevServer::port(&data),
            Err(error) => {
                not_read(application_id, &error.to_string());
                None
            }
        }
    }
}

fn not_read(application_id: &str, cause: &str) {
    LOG.debug(
        "React Native dev server not read",
        &[("app", LogValue::private(application_id)), ("cause", LogValue::private(cause))],
    );
}

#[async_trait]
impl ReactNativeToolProvider for IosSimulatorReactNativeTool {
    fn provider_id(&self) -> String {
        IOS_SIMULATOR_TOOLS_PROVIDER_ID.to_owned()
    }

    /// The port the app's own preferences name, read from its data container on this Mac. A
    /// simulator shares the host's loopback, so that port on 127.0.0.1 is the app's Metro. It comes
    /// first and the Mac's live JavaScript servers follow, because Expo's list of recently opened
    /// dev servers is a history whose newest entry may be a Metro that is gone.
    async fn react_native_metro_candidates(
        &self,
        access: &Arc<dyn ReactNativeSessionAccess>,
        application_id: &str,
    ) -> TrailResult<Vec<MetroEndpoint>> {
        let live = self.metro_ports.candidates();
        let native_identifier = access.device_id();
        let port = self.application_dev_server_port(application_id, native_identifier.native_identifier()).await;
        let Some(port) = port else { return Ok(live) };
        let mut candidates = vec![MetroEndpoint::new(port)];
        candidates.extend(live.into_iter().filter(|endpoint| endpoint.port != port));
        Ok(candidates)
    }

    /// React Native reports `UIDevice.name`, which on a simulator is the simulator's name.
    async fn react_native_device_identity(
        &self,
        _access: &Arc<dyn ReactNativeSessionAccess>,
        device: &DeviceDescriptor,
    ) -> TrailResult<ReactNativeDeviceIdentity> {
        Ok(ReactNativeDeviceIdentity::new(ReactNativePlatform::Ios, device.name.clone()))
    }
}
