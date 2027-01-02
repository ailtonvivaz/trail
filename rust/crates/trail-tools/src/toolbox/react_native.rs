use super::{ToolProvider, ToolSessionContext, TrailToolbox};
use async_trait::async_trait;
use std::sync::Arc;
use trail_base::TrailResult;
use trail_device::DeviceDescriptor;
use trail_diagnostics::{LogBackfillScope, LogFollowProviderSubscription, LogFollowRequest, LogSource};
pub use trail_react_native::AppMetro;
use trail_react_native::{
    ReactNativeInspectorLocator, ReactNativeLocated, ReactNativeOwnershipLogs, ReactNativeSessionAccess,
    ReactNativeToolProvider, locate_react_native, react_native_provider_missing,
};
use trail_session::DeviceSessionAccess;

/// Only an instance whose engine confirms the selected build, generation,
/// local port and development load can supply a debugger identity.
#[async_trait]
pub trait AppMetroProvider: ToolProvider {
    async fn app_metro(&self, application_id: &str, context: &ToolSessionContext) -> TrailResult<AppMetro>;
}

impl TrailToolbox {
    pub async fn locate_app_metro(
        &self,
        application_id: &str,
        access: &DeviceSessionAccess,
        locator: &ReactNativeInspectorLocator,
    ) -> TrailResult<ReactNativeLocated> {
        let context = ToolSessionContext::new(access);
        let (_, provider) =
            self.tool::<dyn AppMetroProvider>(&context, |base| react_native_provider_missing(base.provider_id()))?;
        let app = provider.app_metro(application_id, &context).await?;
        let located = locator.locate_app(&app).await;
        // A full reload or relaunch can replace the app while Metro is answering.
        if located.target.is_some() && provider.app_metro(application_id, &context).await? != app {
            return Err(trail_base::TrailError::new(
                trail_base::TrailErrorCode::CapabilityUnavailable,
                "The app reloaded while locating its inspector.",
            )
            .detail("reason", "instance_metro_changed")
            .retryable(true));
        }
        Ok(located)
    }

    /// Finds the selected app's React Native inspector on this device over HTTP. A physical device's
    /// candidates prove which one runs here through a short debugger session each (only on targets
    /// that allow several debuggers) and this device's log, once per app instance.
    /// `other_devices` are the other devices Trail knows on the same platform: a target reporting
    /// one of their names belongs to that device, never to this one.
    pub async fn locate_react_native(
        &self,
        application_id: &str,
        device: &DeviceDescriptor,
        other_devices: &[DeviceDescriptor],
        access: &DeviceSessionAccess,
        locator: &ReactNativeInspectorLocator,
    ) -> TrailResult<ReactNativeLocated> {
        let context = ToolSessionContext::new(access);
        let (_, provider) = self
            .tool::<dyn ReactNativeToolProvider>(&context, |base| react_native_provider_missing(base.provider_id()))?;
        let session: Arc<dyn ReactNativeSessionAccess> = Arc::new(context);
        let logs: Arc<dyn ReactNativeOwnershipLogs> = Arc::new(OwnershipLogs(self.clone()));
        locate_react_native(application_id, device, other_devices, &session, &provider, &logs, locator).await
    }
}

struct OwnershipLogs(TrailToolbox);

#[async_trait]
impl ReactNativeOwnershipLogs for OwnershipLogs {
    async fn follow_ownership_log(
        &self,
        application_id: &str,
        access: &Arc<dyn ReactNativeSessionAccess>,
    ) -> TrailResult<LogFollowProviderSubscription> {
        let context = ToolSessionContext::of(access)?;
        let request = LogFollowRequest::new(
            LogBackfillScope::Application,
            Some(application_id.to_owned()),
            Some(LogSource::System),
        )?;
        self.0.follow_logs_including_ownership_markers(&request, &context.access).await
    }
}
