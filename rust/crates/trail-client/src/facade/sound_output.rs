//! Where a simulator or emulator plays its sound on the Mac.

use trail_api as api;
use trail_client_models::{SoundOutputChange, SoundOutputState};

use super::{mapped, send};
use crate::{TrailClient, TrailClientResult};

impl TrailClient {
    /// Where the device plays on the Mac. Opens no Session and never asks for a permission.
    pub async fn sound_output(&self, device_id: &str) -> TrailClientResult<SoundOutputState> {
        self.validate_operation_identity(device_id)?;
        let request = api::SoundOutputRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        };
        mapped(send!(self, get_sound_output, request))
    }

    pub async fn change_sound_output(
        &self,
        change: &SoundOutputChange,
        device_id: &str,
    ) -> TrailClientResult<SoundOutputState> {
        self.validate_operation_identity(device_id)?;
        let request = change.change_request(device_id, self.client_kind, self.client_instance_id.clone());
        mapped(send!(self, set_sound_output, request))
    }
}
