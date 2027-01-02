//! Where a device plays on the host and whether anyone hears it.

use trail_base::{DeviceId, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::SoundOutputState;

use super::DaemonApplication;

static LOG: Logger = Logger::new(Area::Daemon, "sound-output");

impl DaemonApplication {
    fn require_sound_target(&self, device_id: &DeviceId) -> TrailResult<()> {
        self.require_admission()?;
        if device_id.is_instance() {
            self.runtime.instances().require_sound_output(device_id)?;
        }
        Ok(())
    }

    pub async fn sound_output(&self, device_id: &DeviceId) -> TrailResult<SoundOutputState> {
        self.require_sound_target(device_id)?;
        Ok(self.sound_outputs.controller.state(device_id).await)
    }

    /// The state of a device's sound now, then each change.
    pub async fn sound_output_changes(&self, device_id: &DeviceId) -> EventStream<SoundOutputState> {
        if device_id.is_instance()
            && let Err(error) = self.runtime.instances().require_sound_output(device_id)
        {
            LOG.debug("The app has no sound output stream", &[("error.code", LogValue::public(error.code))]);
            return trail_base::event_stream(trail_base::Buffering::Newest(1)).1;
        }
        self.sound_outputs.controller.changes(device_id).await
    }

    /// Exactly one change, whoever asks. The output and whether agents are heard stay with the device;
    /// muting during an agent's use lasts as long as that use.
    pub async fn change_sound_output(
        &self,
        device_id: &DeviceId,
        output: Option<&str>,
        muted: Option<bool>,
        mute_for_agents: Option<bool>,
    ) -> TrailResult<SoundOutputState> {
        self.require_sound_target(device_id)?;
        if self.runtime.foreign_holder(device_id).is_some() {
            return Err(TrailError::new(
                TrailErrorCode::DeviceInUse,
                "Another Trail is using this device. Change its sound there.",
            ));
        }
        let controller = &self.sound_outputs.controller;
        match (output, muted, mute_for_agents) {
            (Some(output), None, None) => controller.set_output(output, device_id).await,
            (None, None, Some(mute)) => controller.set_mute_for_agents(mute, device_id).await,
            (None, Some(muted), None) => controller.set_muted(muted, device_id).await,
            _ => Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Change one thing: the output, whether it is muted or whether agents mute it.",
            )),
        }
    }
}
