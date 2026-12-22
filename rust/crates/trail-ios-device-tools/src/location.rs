//! Location simulation on a physical iPhone, over the instruments hub (a developer disk image must
//! be mounted). The simulation lives only while the generation keeps its connection, so:
//! - simulating needs a confirmation (once per Session);
//! - "the device was not being simulated" is written to the restore ledger BEFORE the first change,
//!   and put back (a clear) at the end of the Session, after a lost connection at the next
//!   acquisition, and when the daemon stops. A clear by the person also forgets the entry.
//!
//! Trail never moves the real GPS: the iPhone reports the simulated position to every app until it
//! is cleared.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{TrailResult, shortest_decimal};
use trail_device::DeviceRestoreKey;
use trail_ios_device_contracts::{IosDeviceCallKind, IosDeviceLocationRestore, IosDeviceStateToolsConnection};
use trail_ios_device_diagnostics::{IosDeviceCallError, IosDeviceMissingService, IosDeviceToolCall};
use trail_location::{LocationCoordinates, LocationSessionAccess, LocationToolProvider};
use trail_runtime::{ConfirmableEffect, ConfirmationRequest};
use trail_tools::{ToolCapabilityId, ToolProvider, ToolSessionContext};

use crate::change_guard::{IosDeviceChangeGuarding, IosDeviceSessionChangeGuard, restore_value};
use crate::tool_provider::IosDeviceToolsProvider;

#[async_trait]
impl LocationToolProvider for IosDeviceToolsProvider {
    fn provider_id(&self) -> &str {
        ToolProvider::provider_id(self)
    }

    async fn set_location(
        &self,
        coordinates: LocationCoordinates,
        access: &Arc<dyn LocationSessionAccess>,
    ) -> TrailResult<()> {
        let context = ToolSessionContext::of(access)?;
        self.require_ios_device(&context)?;
        let change_guard = IosDeviceSessionChangeGuard::new(&context.access);
        IosDeviceToolCall::state(
            &context,
            ToolCapabilityId::Location,
            "set",
            IosDeviceMissingService::DeveloperDiskImage,
            IosDeviceCallKind::Change,
            |connection: Arc<dyn IosDeviceStateToolsConnection>| async move {
                Self::simulate_location(coordinates, connection.as_ref(), &change_guard).await
            },
        )
        .await
    }

    async fn clear_location(&self, access: &Arc<dyn LocationSessionAccess>) -> TrailResult<()> {
        let context = ToolSessionContext::of(access)?;
        self.require_ios_device(&context)?;
        let change_guard = IosDeviceSessionChangeGuard::new(&context.access);
        IosDeviceToolCall::state(
            &context,
            ToolCapabilityId::Location,
            "clear",
            IosDeviceMissingService::DeveloperDiskImage,
            IosDeviceCallKind::Change,
            |connection: Arc<dyn IosDeviceStateToolsConnection>| async move {
                Self::clear_simulated_location(connection.as_ref(), &change_guard).await
            },
        )
        .await
    }
}

/// The steps take the connection and the guard, not the Session, so they are tested with fakes.
impl IosDeviceToolsProvider {
    pub(crate) async fn simulate_location(
        coordinates: LocationCoordinates,
        connection: &dyn IosDeviceStateToolsConnection,
        change_guard: &dyn IosDeviceChangeGuarding,
    ) -> Result<(), IosDeviceCallError> {
        let services = connection.location_services()?;
        change_guard.confirm(&ConfirmationRequest::new(
            ConfirmableEffect::LOCATION_SIMULATE,
            format!(
                "Simulates this iPhone's location at {}, {} for every app until the Session ends; Trail then puts the \
                 real location back.",
                degrees(coordinates.latitude),
                degrees(coordinates.longitude)
            ),
        ))?;
        // Before the change: a daemon that dies after this line still clears the simulation at the
        // next acquisition.
        change_guard.record_restore(
            DeviceRestoreKey::LOCATION_SIMULATION,
            restore_value(&IosDeviceLocationRestore { simulated: false })?,
        )?;
        services.simulate_location(coordinates.latitude, coordinates.longitude).await?;
        Ok(())
    }

    pub(crate) async fn clear_simulated_location(
        connection: &dyn IosDeviceStateToolsConnection,
        change_guard: &dyn IosDeviceChangeGuarding,
    ) -> Result<(), IosDeviceCallError> {
        let services = connection.location_services()?;
        services.clear_simulated_location().await?;
        // The device is back to its real location: nothing left to restore.
        change_guard.forget_restore(&DeviceRestoreKey::LOCATION_SIMULATION)?;
        Ok(())
    }
}

/// A coordinate as the confirmation names it, always with a decimal part.
fn degrees(value: f64) -> String {
    let text = shortest_decimal(value);
    if text.contains(['.', 'e']) { text } else { format!("{text}.0") }
}
