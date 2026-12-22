use crate::permissions::{PermissionContract, PermissionsToolProvider};
use crate::toolbox::{ToolSessionContext, TrailToolbox};
use async_trait::async_trait;
use std::time::Duration;
use trail_base::{DeviceId, EventStream, TrailError, TrailErrorCode, TrailResult, capability_of};
use trail_session::DeviceSessionAccess;

/// The safety interval of a provider that does not observe permission changes.
pub const DEFAULT_PERMISSIONS_SAFETY_INTERVAL: Duration = Duration::from_secs(3);

/// A provider that can tell when an application's permissions may have changed, so an observer
/// re-reads them on a platform signal instead of on a blind timer.
///
/// Optional: a permissions provider without it is observed on the safety interval alone. A signal
/// carries no value, only "read again"; it may fire for changes that are not this application's
/// (the reader drops equal values), but it must not miss one that the read would see.
#[async_trait]
pub trait PermissionsChangeObserving: PermissionsToolProvider {
    /// How often an observer re-reads even without a signal (a net for a change the platform does
    /// not signal), sized to what one read costs on the platform.
    fn permissions_safety_interval(&self) -> Duration;

    /// Signals until the stream is dropped, which releases whatever the provider holds for it. The
    /// stream is built once per observation; a signal must not cost a device round trip. It ends by
    /// itself when the platform source goes away.
    async fn permission_changes(&self, bundle_id: &str, context: &ToolSessionContext) -> TrailResult<EventStream<()>>;
}

impl TrailToolbox {
    /// The safety interval of the device's provider, known without a Session.
    pub fn permissions_safety_interval(&self, device_id: &DeviceId) -> Duration {
        self.provider_in(device_id.namespace())
            .and_then(capability_of::<dyn PermissionsChangeObserving, _>)
            .map_or(DEFAULT_PERMISSIONS_SAFETY_INTERVAL, |observing| observing.permissions_safety_interval())
    }

    /// Opens the provider's permission change signal for `bundle_id`. A provider without one
    /// answers `capability_unavailable`: the observer then re-reads on its safety interval only.
    /// The stream may need the Session behind `access` (the Android signal borrows its lease), so
    /// the caller keeps that lease until it stops consuming the stream.
    pub async fn observe_permission_changes(
        &self,
        bundle_id: &str,
        access: &DeviceSessionAccess,
    ) -> TrailResult<EventStream<()>> {
        PermissionContract::validate(bundle_id)?;
        let context = ToolSessionContext::new(access);
        let (_, observing) = self.tool::<dyn PermissionsChangeObserving>(&context, |base| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The Tool provider does not signal permission changes.",
            )
            .detail("providerId", base.provider_id())
            .detail("capability", "permissions")
            .detail("operation", "observe")
        })?;
        observing.permission_changes(bundle_id, &context).await
    }
}
