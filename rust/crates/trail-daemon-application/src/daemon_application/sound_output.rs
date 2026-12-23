//! Where a device plays on the host and whether anyone hears it.

use trail_base::{DeviceId, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_tools::{SoundOutputRequester, SoundOutputState};

use super::DaemonApplication;

impl DaemonApplication {
    pub async fn sound_output(&self, device_id: &DeviceId) -> TrailResult<SoundOutputState> {
        self.require_admission()?;
        Ok(self.sound_outputs.controller.state(device_id).await)
    }

    /// The state of a device's sound now, then each change.
    pub async fn sound_output_changes(&self, device_id: &DeviceId) -> EventStream<SoundOutputState> {
        self.sound_outputs.controller.changes(device_id).await
    }

    /// Exactly one change. The output and what agents are heard are the person's: an agent only mutes
    /// or unmutes, for as long as it uses the device.
    pub async fn change_sound_output(
        &self,
        device_id: &DeviceId,
        output: Option<&str>,
        muted: Option<bool>,
        mute_for_agents: Option<bool>,
        requester: SoundOutputRequester,
    ) -> TrailResult<SoundOutputState> {
        self.require_admission()?;
        if self.runtime.foreign_holder(device_id).is_some() {
            return Err(TrailError::new(
                TrailErrorCode::DeviceInUse,
                "Another Trail is using this device. Change its sound there.",
            ));
        }
        let controller = &self.sound_outputs.controller;
        if (output.is_some() || mute_for_agents.is_some()) && requester != SoundOutputRequester::Person {
            return Err(TrailError::new(
                TrailErrorCode::Forbidden,
                "Only the person chooses where and when a device plays.",
            )
            .detail("reason", "chosen_by_person"));
        }
        match (output, muted, mute_for_agents) {
            (Some(output), None, None) => controller.set_output(output, device_id).await,
            (None, None, Some(mute)) => controller.set_mute_for_agents(mute, device_id).await,
            (None, Some(muted), None) => controller.set_muted(muted, requester, device_id).await,
            _ => Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Change one thing: the output, whether it is muted or whether agents mute it.",
            )),
        }
    }
}
