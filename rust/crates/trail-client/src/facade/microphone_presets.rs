//! The microphone sources saved for an application.

use trail_api as api;
use trail_client_models::{MicrophonePreset, MicrophonePresetCollection};

use super::{Refusal, send};
use crate::{TrailClient, TrailClientResult};

impl TrailClient {
    pub async fn microphone_presets(&self, application_id: &str) -> TrailClientResult<MicrophonePresetCollection> {
        let request = api::MicrophonePresetApplicationRequest { application_id: application_id.to_owned() };
        presets_of(application_id, send!(self, list_microphone_presets, request))
    }

    pub async fn save_microphone_preset(
        &self,
        preset: &MicrophonePreset,
    ) -> TrailClientResult<MicrophonePresetCollection> {
        let request = api::MicrophonePreset::try_from(preset).map_err(Refusal::into_client)?;
        let application_id = preset.selection.application_id.clone().unwrap_or_default();
        presets_of(&application_id, send!(self, save_microphone_preset, request))
    }

    pub async fn delete_microphone_preset(
        &self,
        id: &str,
        application_id: &str,
    ) -> TrailClientResult<MicrophonePresetCollection> {
        let request =
            api::MicrophonePresetDeleteRequest { id: id.to_owned(), application_id: application_id.to_owned() };
        presets_of(application_id, send!(self, delete_microphone_preset, request))
    }
}

fn presets_of(
    application_id: &str,
    answer: api::MicrophonePresetCollection,
) -> TrailClientResult<MicrophonePresetCollection> {
    MicrophonePresetCollection::from_wire(answer, application_id).map_err(Refusal::into_client)
}
