use std::sync::{Arc, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{EventStream, TrailResult};
use trail_location::{LocationCoordinates, LocationSessionAccess, LocationToolProvider};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{ToolCapabilityId, ToolSessionContext};

use crate::emulator::{AndroidCameraEmulatorTarget, AndroidEmulatorToolsProvider};

static LOG: Logger = Logger::new(Area::Android, "location");

/// The longest a first location waits for the guest. The location is set either way.
const FIRST_FIX_LIMIT: Duration = Duration::from_secs(10);

impl AndroidEmulatorToolsProvider {
    /// The guest's "the fix moved" signal, for the first location of this boot; `None` for the
    /// others.
    ///
    /// The first time the guest's GPS turns on after a boot it hands out the Emulator's factory
    /// position, whatever the host set before, and Android then answers apps with that fix for up
    /// to 30 s. Opening the signal turns the GPS on, so Trail takes that fix and not the app.
    async fn first_fix_signal(&self, context: &ToolSessionContext, boot_identity: &str) -> Option<EventStream<()>> {
        let located = {
            let boots = self.platform.located_boots.lock().unwrap_or_else(PoisonError::into_inner);
            boots.get(context.device_id()).is_some_and(|boot| boot == boot_identity)
        };
        if located {
            return None;
        }
        match context.access.observe_device_location_changes().await {
            Ok(changes) => Some(changes),
            Err(error) => {
                // The host still takes the location; only the guest's confirmation is missing.
                LOG.debug(
                    "The guest's location changes cannot be followed; the location is set without confirmation",
                    &[("device", LogValue::private(context.device_id().as_str())), ("cause", LogValue::error(&error))],
                );
                None
            }
        }
    }

    async fn await_first_fix(&self, mut changes: EventStream<()>, context: &ToolSessionContext, boot_identity: &str) {
        let device = || ("device", LogValue::private(context.device_id().as_str()));
        let clock = context.access.runtime_clock();
        tokio::select! {
            change = changes.next() => if change.is_none() {
                LOG.debug("The guest's location changes ended before the first fix", &[device()]);
                return;
            },
            () = clock.sleep_for(FIRST_FIX_LIMIT) => {
                LOG.notice("The guest did not confirm the location; an app may read the previous one", &[device()]);
            }
        }
        self.platform
            .located_boots
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(context.device_id().clone(), boot_identity.to_owned());
    }
}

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
        let control = self.platform.emulator_locator.control(&context)?;
        let first_fix = self.first_fix_signal(&context, &instance.boot_identity).await;
        control.set_gps_fix(coordinates.latitude, coordinates.longitude).await?;
        if let Some(changes) = first_fix {
            self.await_first_fix(changes, &context, &instance.boot_identity).await;
        }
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
