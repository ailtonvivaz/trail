//! Location simulation on a physical Android phone, through the shell's mock-location app op and
//! test providers. Apps can see the fix is a mock. The simulation lives while the Session's feeder
//! runs, so simulating needs a confirmation (once per Session), and what the device had is written
//! to the restore ledger BEFORE the first change: it is put back at the end of the Session, at the
//! next acquisition after a lost connection, and when the daemon stops.

use std::sync::Arc;

use async_trait::async_trait;
use trail_android_device::AndroidMockLocationConnection;
use trail_base::TrailResult;
use trail_device::{DeviceRestoreKey, DeviceRestoreLifetime};
use trail_location::{LocationCoordinates, LocationSessionAccess, LocationToolProvider};
use trail_runtime::{ConfirmableEffect, ConfirmationRequest, SessionCallConfirmation};
use trail_tools::{
    ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus, ToolOperationAvailability, ToolSessionContext,
};

use super::AndroidDeviceToolsProvider;

#[async_trait]
impl LocationToolProvider for AndroidDeviceToolsProvider {
    fn provider_id(&self) -> &str {
        self.id()
    }

    async fn set_location(
        &self,
        coordinates: LocationCoordinates,
        access: &Arc<dyn LocationSessionAccess>,
    ) -> TrailResult<()> {
        let context = ToolSessionContext::of(access)?;
        self.validate(&context)?;
        let instance = self.require_instance(&context).await?;
        let (latitude, longitude) = (coordinates.latitude, coordinates.longitude);
        let summary = format!(
            "Simulates this Android device's location at {latitude:?}, {longitude:?} for every app until the \
             Session ends (apps can see it is a mock location); Trail then puts the real location back."
        );
        context.access.require_confirmation(
            &ConfirmationRequest::new(ConfirmableEffect::LOCATION_SIMULATE, &summary),
            SessionCallConfirmation::is_confirmed(),
        )?;
        let original = context
            .access
            .with_platform_connection(|connection: Arc<dyn AndroidMockLocationConnection>| async move {
                connection.mock_location_original().await
            })
            .await?;
        // Before the change: a daemon that dies after this line still undoes it at the next
        // acquisition. The ledger keeps the first original, so a second call never overwrites it.
        context.access.record_restore(
            DeviceRestoreKey::LOCATION_SIMULATION,
            &original,
            DeviceRestoreLifetime::Session,
        )?;
        context
            .access
            .with_platform_connection(|connection: Arc<dyn AndroidMockLocationConnection>| async move {
                connection.simulate_location(latitude, longitude).await
            })
            .await?;
        self.confirm_instance(&instance, &context).await
    }

    async fn clear_location(&self, access: &Arc<dyn LocationSessionAccess>) -> TrailResult<()> {
        let context = ToolSessionContext::of(access)?;
        self.validate(&context)?;
        let instance = self.require_instance(&context).await?;
        let restored = context
            .access
            .with_platform_connection(|connection: Arc<dyn AndroidMockLocationConnection>| async move {
                connection.clear_simulated_location().await
            })
            .await?;
        // Only a confirmed restore settles the entry. With no simulation to undo in this Session, an
        // entry in the ledger is an earlier change still pending: the Runtime's restore moments own
        // it.
        if restored {
            context.access.forget_restore(&DeviceRestoreKey::LOCATION_SIMULATION)?;
        }
        self.confirm_instance(&instance, &context).await
    }

    /// `None`: what Trail applied in this Session answers.
    async fn read_device_location(
        &self,
        access: &Arc<dyn LocationSessionAccess>,
    ) -> TrailResult<Option<LocationCoordinates>> {
        let context = ToolSessionContext::of(access)?;
        self.validate(&context)?;
        Ok(None)
    }
}

impl AndroidDeviceToolsProvider {
    pub(super) fn mock_location_capability(&self) -> ToolCapabilityAvailability {
        let status = if self.adb_executable_path.is_some() {
            ToolCapabilityStatus::Ready
        } else {
            ToolCapabilityStatus::Unavailable
        };
        let diagnostic = self.host_tool_diagnostic.clone().filter(|_| self.adb_executable_path.is_none());
        let operations =
            ["clear", "current", "set"].map(|id| ToolOperationAvailability::new(id, status, diagnostic.clone()));
        ToolCapabilityAvailability::new(ToolCapabilityId::Location, status, operations.to_vec(), diagnostic)
    }
}
