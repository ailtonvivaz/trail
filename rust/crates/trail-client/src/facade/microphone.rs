//! What a simulator hears as its microphone, and the driver on the Mac that feeds it.

use trail_api as api;
use trail_client_models::{MicrophoneDriverAction, MicrophoneDriverState, MicrophoneSelection, MicrophoneState};

use super::{mapped, send};
use crate::{TrailClient, TrailClientResult};

impl TrailClient {
    pub async fn microphone(&self, device_id: &str) -> TrailClientResult<MicrophoneState> {
        self.validate_operation_identity(device_id)?;
        let request = api::MicrophoneDeviceRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        };
        mapped(send!(self, get_microphone, request))
    }

    pub async fn set_microphone(
        &self,
        selection: &MicrophoneSelection,
        device_id: &str,
    ) -> TrailClientResult<MicrophoneState> {
        self.validate_operation_identity(device_id)?;
        let request = selection.set_source_request(device_id, self.client_kind, self.client_instance_id.clone());
        mapped(send!(self, set_microphone, request))
    }

    pub async fn microphone_driver(&self) -> TrailClientResult<MicrophoneDriverState> {
        let request = api::MicrophoneDriverRequest {
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        };
        Ok(send!(self, get_microphone_driver, request).into())
    }

    /// The change waits for the administrator password, for Core Audio to come back and, when asked,
    /// for every silenced simulator to restart.
    pub async fn change_microphone_driver(
        &self,
        action: MicrophoneDriverAction,
        restart_simulators: bool,
        confirmed_simulator_ids: Option<Vec<String>>,
    ) -> TrailClientResult<MicrophoneDriverState> {
        let request = action.change_request(
            restart_simulators,
            confirmed_simulator_ids,
            self.client_kind,
            self.client_instance_id.clone(),
        );
        Ok(send!(self, change_microphone_driver, request).into())
    }
}
