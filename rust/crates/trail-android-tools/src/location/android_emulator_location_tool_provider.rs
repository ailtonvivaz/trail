use std::sync::Arc;

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_location::{LocationCoordinates, LocationSessionAccess, LocationToolProvider};
use trail_tools::{ToolCapabilityId, ToolSessionContext};

use crate::emulator::{AndroidCameraEmulatorTarget, AndroidEmulatorToolsProvider};

#[async_trait]
impl LocationToolProvider for AndroidEmulatorToolsProvider {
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
        self.platform
            .emulator_locator
            .control(&context)?
            .set_gps_fix(coordinates.latitude, coordinates.longitude)
            .await?;
        self.verify_environment_boot_fence(&instance, "location.set", &context).await
    }

    async fn clear_location(&self, access: &Arc<dyn LocationSessionAccess>) -> TrailResult<()> {
        let context = ToolSessionContext::of(access)?;
        self.validate(&context)?;
        Err(self.environment_unsupported_error(
            ToolCapabilityId::Location,
            "clear",
            &context,
            "Android Emulator does not expose a supported primitive for clearing a simulated location.",
        ))
    }

    /// The fix the Emulator reports over its own gRPC endpoint (a Trail boot). An Emulator Trail
    /// did not start answers `None`, and the location Trail applied stands in.
    async fn read_device_location(
        &self,
        access: &Arc<dyn LocationSessionAccess>,
    ) -> TrailResult<Option<LocationCoordinates>> {
        let context = ToolSessionContext::of(access)?;
        self.validate(&context)?;
        let AndroidCameraEmulatorTarget::Live { control, .. } = self.platform.emulator_locator.target(&context)? else {
            return Ok(None);
        };
        let (latitude, longitude) = control.gps_fix().await?;
        Ok(Some(LocationCoordinates::new(latitude, longitude)?))
    }
}
