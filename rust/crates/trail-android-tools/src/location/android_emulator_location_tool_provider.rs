use std::sync::{Arc, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use trail_android_control::AndroidEmulatorControlling;
use trail_base::{EventStream, TrailResult};
use trail_location::{LocationCoordinates, LocationSessionAccess, LocationToolProvider};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{ToolCapabilityId, ToolSessionContext};

use crate::emulator::{AndroidCameraEmulatorTarget, AndroidEmulatorToolsProvider};

static LOG: Logger = Logger::new(Area::Android, "location");

/// The longest a first location waits for the guest: as long as Android may answer an app with the
/// fix it had before. The wait ends as soon as the guest signals, and the location is set either way.
const FIRST_FIX_LIMIT: Duration = Duration::from_secs(30);

/// How long the asked point has to reach a guest that already follows the host.
const RETURN_LIMIT: Duration = Duration::from_secs(3);

/// How long the guest has to signal before the point moves by [`NUDGE_DEGREES`]. The Emulator
/// feeds the guest once a second.
const NUDGE_INTERVAL: Duration = Duration::from_millis(1_500);

/// About 2 m of latitude: over the 0.5 m the guest signals, and close enough for an app that reads
/// it before the asked point is back.
const NUDGE_DEGREES: f64 = 0.000_02;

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

    /// Waits until the guest delivers `target`, which the host already has.
    ///
    /// The guest signals a move, not its first fix. When that fix already is `target` nothing would
    /// ever signal, so the point moves a little and comes back; the last point sent is `target`.
    ///
    /// A signal with the point away also says the guest left its old fix, and a slow guest may only
    /// ever signal then: the point comes back and has [`RETURN_LIMIT`] to be delivered.
    async fn await_first_fix(
        &self,
        mut changes: EventStream<()>,
        target: LocationCoordinates,
        control: &dyn AndroidEmulatorControlling,
        context: &ToolSessionContext,
        boot_identity: &str,
    ) -> TrailResult<()> {
        let device = || ("device", LogValue::private(context.device_id().as_str()));
        let clock = context.access.runtime_clock();
        let mut limit = clock.sleep_for(FIRST_FIX_LIMIT);
        let nudged = target.latitude - NUDGE_DEGREES.copysign(target.latitude);
        let mut at_target = true;
        let mut returning = false;
        let followed = loop {
            tokio::select! {
                change = changes.next() => match change {
                    Some(()) if at_target => break true,
                    Some(()) => {
                        returning = true;
                        limit = clock.sleep_for(RETURN_LIMIT);
                    }
                    None => {
                        LOG.debug("The guest's location changes ended before the first fix", &[device()]);
                        break false;
                    }
                },
                () = &mut limit => {
                    if returning {
                        LOG.debug("The guest moved to the location without signalling the last step", &[device()]);
                        break true;
                    }
                    LOG.notice("The guest did not confirm the location; an app may read the previous one", &[device()]);
                    break true;
                }
                () = clock.sleep_for(NUDGE_INTERVAL), if !returning => {}
            }
            at_target = !at_target;
            control.set_gps_fix(if at_target { target.latitude } else { nudged }, target.longitude).await?;
        };
        if !at_target {
            control.set_gps_fix(target.latitude, target.longitude).await?;
        }
        if followed {
            self.platform
                .located_boots
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .insert(context.device_id().clone(), boot_identity.to_owned());
        }
        Ok(())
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
            self.await_first_fix(changes, coordinates, control.as_ref(), &context, &instance.boot_identity).await?;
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
