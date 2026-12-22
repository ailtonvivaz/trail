//! React Native inspection on a physical iPhone. A Debug build of a React Native app on an iPhone
//! reaches the Mac's Metro over the network; Trail reaches the same Metro on this Mac's loopback.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_device::{DeviceDescriptor, PhysicalDeviceDiagnostic};
use trail_ios_device_contracts::{
    IosDeviceCallKind, IosDeviceCrashConnection, IosDeviceFailureContainment, IosDeviceFailureContext,
    IosDeviceFileDomain, IosDeviceServiceFailure,
};
use trail_ios_device_diagnostics::{IosDeviceToolCall, IosDeviceToolsLog};
use trail_logging::LogValue;
use trail_react_native::{
    MetroEndpoint, ReactNativeAppleDevServer, ReactNativeDeviceIdentity, ReactNativePlatform, ReactNativeSessionAccess,
    ReactNativeToolProvider,
};
use trail_tools::{ToolProvider, ToolSessionContext};

use crate::tool_provider::IosDeviceToolsProvider;

#[async_trait]
impl ReactNativeToolProvider for IosDeviceToolsProvider {
    fn provider_id(&self) -> String {
        ToolProvider::provider_id(self).to_owned()
    }

    /// The port is the one the app's own preferences name, pulled from its data container (a
    /// development-signed app lends it, like `devicectl device copy from`). Preferences that name
    /// none (an app on its built-in address) fall back to the Mac's live JavaScript servers.
    async fn react_native_metro_candidates(
        &self,
        access: &Arc<dyn ReactNativeSessionAccess>,
        application_id: &str,
    ) -> TrailResult<Vec<MetroEndpoint>> {
        let context = ToolSessionContext::of(access)?;
        self.require_ios_device(&context)?;
        // The named port first; the Mac's live servers after it, because Expo's list of recently
        // opened dev servers is a history and its newest entry may be a Metro that is gone.
        let live = self.host_metro_ports.candidates();
        let Some(port) = Self::application_dev_server_port(application_id, &context).await else { return Ok(live) };
        let mut candidates = vec![MetroEndpoint::new(port)];
        candidates.extend(live.into_iter().filter(|endpoint| endpoint.port != port));
        Ok(candidates)
    }

    /// Since iOS 16 an app sees `UIDevice.name` as the generic model name ("iPhone") unless it has
    /// the user-assigned-name entitlement, so both names match. Two iPhones running the app on one
    /// Metro both report "iPhone": which target runs here is proven by this iPhone's log.
    async fn react_native_device_identity(
        &self,
        access: &Arc<dyn ReactNativeSessionAccess>,
        device: &DeviceDescriptor,
    ) -> TrailResult<ReactNativeDeviceIdentity> {
        let context = ToolSessionContext::of(access)?;
        self.require_ios_device(&context)?;
        let mut identity = ReactNativeDeviceIdentity::new(ReactNativePlatform::Ios, device.name.clone());
        identity.alternative_names = ReactNativeDeviceIdentity::apple_generic_names(device.hardware_model.as_deref())
            .iter()
            .map(|name| (*name).to_owned())
            .collect();
        identity.requires_ownership_proof = true;
        Ok(identity)
    }
}

/// The copy of an app's preferences, removed when it goes out of scope.
struct PreferencesCopy(PathBuf);

impl Drop for PreferencesCopy {
    fn drop(&mut self) {
        match std::fs::remove_file(&self.0) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => IosDeviceToolsLog::REACT_NATIVE
                .debug("React Native preferences copy not removed", &[("error", LogValue::error(&error))]),
        }
    }
}

impl IosDeviceToolsProvider {
    async fn application_dev_server_port(application_id: &str, context: &ToolSessionContext) -> Option<u16> {
        let copy =
            PreferencesCopy(std::env::temp_dir().join(format!("trail-rn-preferences-{}.plist", uuid::Uuid::new_v4())));
        let not_read = |error: &dyn std::error::Error| {
            // A release build lends no container; an app never opened has no preferences yet.
            IosDeviceToolsLog::REACT_NATIVE.debug(
                "React Native dev server not read",
                &[
                    ("device", LogValue::id(context.device_id().as_str())),
                    ("app", LogValue::private(application_id)),
                    ("error", LogValue::private(error.to_string())),
                ],
            );
        };
        if let Err(error) = Self::pull_preferences(application_id, &copy.0, context).await {
            not_read(&error);
            return None;
        }
        match std::fs::read(&copy.0) {
            Ok(data) => ReactNativeAppleDevServer::port(&data),
            Err(error) => {
                not_read(&error);
                None
            }
        }
    }

    /// Through `IosDeviceToolCall`: the device refusing the container (a system app such as
    /// Settings, a release build) would leave the borrow as a raw service failure, which the Session
    /// reads as a dead connection and retires itself.
    async fn pull_preferences(
        application_id: &str,
        destination: &Path,
        context: &ToolSessionContext,
    ) -> TrailResult<()> {
        let device_id = context.device_id();
        let domain = IosDeviceFileDomain::AppDataContainer { bundle_identifier: application_id.to_owned() };
        let path = format!("Library/Preferences/{application_id}.plist");
        IosDeviceToolCall::run(
            &context.access,
            |failure: IosDeviceServiceFailure| {
                IosDeviceFailureContainment::trail_error(
                    &failure,
                    IosDeviceCallKind::Read,
                    device_id,
                    true,
                    IosDeviceFailureContext::Other,
                    PhysicalDeviceDiagnostic::OsVersionUnsupported,
                    &[],
                    None,
                )
            },
            |connection: Arc<dyn IosDeviceCrashConnection>| async move {
                connection.device_services()?.pull_file(&domain, &path, destination).await.map(drop)
            },
        )
        .await
    }
}
