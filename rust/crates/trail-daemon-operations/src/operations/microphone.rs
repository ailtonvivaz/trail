//! What a device's microphone hears, the presets of each app and the Trail Microphone driver.

use trail_api as api;
use trail_base::TrailResult;
use trail_daemon_application::{
    DaemonMicrophoneDriverAction, DaemonMicrophoneDriverReport, DaemonMicrophonePresetLibrary,
};
use trail_tools::MicrophoneSelection;

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "listMicrophonePresets" => list_presets,
    "saveMicrophonePreset" => save_preset,
    "deleteMicrophonePreset" => delete_preset,
    "getMicrophone" => get,
    "setMicrophone" => set,
    "getMicrophoneDriver" => driver,
    "changeMicrophoneDriver" => change_driver,
}

/// The preset library of one app, as the contract answers it.
pub fn microphone_preset_collection(library: &DaemonMicrophonePresetLibrary) -> api::MicrophonePresetCollection {
    api::MicrophonePresetCollection {
        application_id: library.application_id.clone(),
        presets: library
            .presets
            .iter()
            .map(|preset| {
                trail_wire::microphone_preset(
                    &library.application_id,
                    &preset.id,
                    &preset.name,
                    &preset.selection,
                    preset.pinned,
                    preset.used_at,
                )
            })
            .collect(),
    }
}

/// The driver report, as the contract answers it.
pub fn microphone_driver_report(report: &DaemonMicrophoneDriverReport) -> TrailResult<api::MicrophoneDriverState> {
    let open: Vec<(&str, &str)> = report
        .open_simulators
        .iter()
        .map(|simulator| (simulator.device_id.as_str(), simulator.name.as_str()))
        .collect();
    let silenced: Vec<(&str, &str)> = report
        .simulators_without_sound
        .iter()
        .map(|simulator| (simulator.device_id.as_str(), simulator.name.as_str()))
        .collect();
    trail_wire::microphone_driver_state(report.status.as_str(), &open, &silenced)
}

async fn list_presets(call: Call) -> OperationResult {
    let request: api::MicrophonePresetApplicationRequest = call.body()?;
    let library = call.application().microphone_presets(&request.application_id)?;
    OperationReply::json(&microphone_preset_collection(&library))
}

async fn save_preset(call: Call) -> OperationResult {
    let request: api::MicrophonePreset = call.body()?;
    let selection = request.selection;
    let selection = MicrophoneSelection {
        source: selection.source,
        application_id: Some(selection.application_id),
        path: selection.path,
        r#loop: selection.r#loop,
        text: selection.text,
        voice: selection.voice,
        language: selection.language,
        input: None,
    };
    let library = call.application().save_microphone_preset(
        &request.id,
        &request.name,
        selection,
        request.pinned.unwrap_or(true),
    )?;
    OperationReply::json(&microphone_preset_collection(&library))
}

async fn delete_preset(call: Call) -> OperationResult {
    let request: api::MicrophonePresetDeleteRequest = call.body()?;
    let library = call.application().delete_microphone_preset(&request.application_id, &request.id)?;
    OperationReply::json(&microphone_preset_collection(&library))
}

async fn get(call: Call) -> OperationResult {
    let request: api::MicrophoneDeviceRequest = call.body()?;
    let (device_id, owner) = call
        .device_and_owner(&request.device_id, request.client_kind, &request.client_instance_id, "tools.microphone.get")
        .await?;
    let state = call.application().microphone(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::microphone_state(&state)?)
}

async fn set(call: Call) -> OperationResult {
    let request: api::MicrophoneSetSourceRequest = call.body()?;
    let selection = MicrophoneSelection {
        source: request.source,
        application_id: request.application_id,
        path: request.path,
        r#loop: request.r#loop,
        text: request.text,
        voice: request.voice,
        language: request.language,
        input: request.input,
    };
    let (device_id, owner) = call
        .device_and_owner(&request.device_id, request.client_kind, &request.client_instance_id, "tools.microphone.set")
        .await?;
    let state = call.application().set_microphone(&device_id, selection, &owner).await?;
    OperationReply::json(&trail_wire::microphone_state(&state)?)
}

async fn driver(call: Call) -> OperationResult {
    let _: api::MicrophoneDriverRequest = call.body()?;
    let report = call.application().microphone_driver_status().await?;
    OperationReply::json(&microphone_driver_report(&report)?)
}

async fn change_driver(call: Call) -> OperationResult {
    let request: api::MicrophoneDriverChangeRequest = call.body()?;
    let action = match request.action {
        api::MicrophoneDriverChangeRequestAction::Install => DaemonMicrophoneDriverAction::Install,
        api::MicrophoneDriverChangeRequestAction::Remove => DaemonMicrophoneDriverAction::Remove,
    };
    let report = call
        .application()
        .change_microphone_driver(
            action,
            request.restart_simulators.unwrap_or(false),
            request.confirmed_simulator_ids.as_deref(),
        )
        .await?;
    OperationReply::json(&microphone_driver_report(&report)?)
}
