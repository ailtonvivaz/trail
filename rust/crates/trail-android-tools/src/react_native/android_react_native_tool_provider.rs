use std::sync::Arc;

use async_trait::async_trait;
use trail_android::AndroidDeviceUser;
use trail_android::dev_server_reverse::{
    AndroidDevServerReverseLedger, application_dev_server, default_application_dev_server, metro_probe,
    reverse_if_metro,
};
use trail_base::{DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::DeviceDescriptor;
use trail_react_native::{
    HostMetroPorts, MetroEndpoint, ReactNativeDeviceIdentity, ReactNativePlatform, ReactNativeSessionAccess,
    ReactNativeToolProvider,
};
use trail_tools::ToolSessionContext;

use crate::backing::{AndroidToolsBacking, AndroidToolsPlatform};

#[async_trait]
impl<P: AndroidToolsPlatform> ReactNativeToolProvider for AndroidToolsBacking<P> {
    fn provider_id(&self) -> String {
        self.id().to_owned()
    }

    /// The port the app's own preferences name (`debug_http_host`, which Expo's dev launcher
    /// writes too), reversed when the app points at the device's loopback, and looked at alone. An
    /// app that names none uses React Native's default: on a phone `localhost:8081` (reversed), on
    /// an emulator the computer through `10.0.2.2`, so there every JavaScript server listening on
    /// the computer is a candidate, 8081 first. Preferences that cannot be read (release build, adb
    /// hiccup) are looked for at the default port on a phone, with no rule opened, and at every
    /// server of the computer on an emulator.
    async fn react_native_metro_candidates(
        &self,
        access: &Arc<dyn ReactNativeSessionAccess>,
        application_id: &str,
    ) -> TrailResult<Vec<MetroEndpoint>> {
        let context = ToolSessionContext::of(access)?;
        let instance = self.require_instance(&context).await?;
        let Some(adb) = self.adb_executable_path() else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "ADB is unavailable for this Android Tool operation.",
            )
            .detail("providerId", self.id())
            .detail("deviceId", context.device_id().as_str())
            .detail("operation", "reactNative.metroCandidates")
            .cause(TrailErrorCode::HostTransportUnavailable));
        };
        let user = AndroidDeviceUser::resolve(adb, &instance.serial, &self.command_runner).await;
        let setting = application_dev_server(application_id, adb, &instance.serial, &self.command_runner, user).await;
        let physical = self.platform.namespace() == DeviceNamespace::AndroidDevice;
        let Some(server) = setting.dev_server(physical) else {
            // An emulator reaches every port of the computer through `10.0.2.2`; a phone whose app
            // could not be read is looked for at React Native's default port, with no rule opened
            // for it.
            return Ok(if physical {
                vec![MetroEndpoint::new(default_application_dev_server().port)]
            } else {
                HostMetroPorts::default().candidates()
            });
        };
        reverse_if_metro(
            &server,
            adb,
            &instance.serial,
            &self.command_runner,
            &AndroidDevServerReverseLedger::shared(),
            &metro_probe(),
        )
        .await;
        Ok(vec![MetroEndpoint::new(server.port)])
    }

    /// React Native reports `Build.MODEL` in Metro's device name; Trail's own name may be the AVD.
    /// A physical phone's target proves it runs here through the phone's logcat.
    async fn react_native_device_identity(
        &self,
        access: &Arc<dyn ReactNativeSessionAccess>,
        device: &DeviceDescriptor,
    ) -> TrailResult<ReactNativeDeviceIdentity> {
        let context = ToolSessionContext::of(access)?;
        let instance = self.require_instance(&context).await?;
        let arguments =
            ["-s", instance.serial.as_str(), "shell", "getprop", "ro.product.model"].map(str::to_owned).to_vec();
        let result =
            self.run_observability_adb(arguments, "reactNative.deviceIdentity", context.device_id(), 4 * 1_024).await?;
        let model = result.standard_output.trim();
        let name = if model.is_empty() { device.name.clone() } else { model.to_owned() };
        // Two phones of one model report the same name; an emulator's AVD is one per computer.
        let physical = self.platform.namespace() == DeviceNamespace::AndroidDevice;
        let mut identity = ReactNativeDeviceIdentity::new(ReactNativePlatform::Android, name);
        identity.requires_ownership_proof = physical;
        Ok(identity)
    }
}
