//! The device's microphone, its presets and the Trail Microphone driver.

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_tools::{MicrophoneSelection, MicrophoneState};

pub fn microphone_state(state: &MicrophoneState) -> TrailResult<api::MicrophoneState> {
    Ok(api::MicrophoneState {
        device_id: state.device_id.clone(),
        supported_sources: state.supported_sources.clone(),
        unsupported_reason: state.unsupported_reason.clone(),
        source: state.source.clone(),
        application_id: state.application_id.clone(),
        injecting: state.injecting,
        pending: state.pending,
        permission: state.permission.clone(),
        history: state
            .history
            .iter()
            .map(|event| api::MicrophoneEvent {
                source: event.source.clone(),
                kind: event.kind.clone(),
                timestamp: event.timestamp,
                duration: event.duration,
                text: event.text.clone(),
                file_name: event.file_name.clone(),
            })
            .collect(),
        level: state.level,
        selection: state.selection.as_ref().and_then(microphone_selection),
        audio_duration: state.audio_duration,
        inputs: Some(
            state
                .inputs
                .iter()
                .take(64)
                .map(|input| api::MicrophoneInput { id: input.id.clone(), name: input.name.clone() })
                .collect(),
        ),
        default_input: state.default_input.clone(),
    })
}

/// A selection with its app; `None` without one (the wire always names the app).
pub fn microphone_selection(selection: &MicrophoneSelection) -> Option<api::MicrophoneSelection> {
    let application_id = selection.application_id.clone()?;
    Some(api::MicrophoneSelection {
        source: selection.source.clone(),
        application_id,
        path: selection.path.clone(),
        r#loop: selection.r#loop,
        text: selection.text.clone(),
        voice: selection.voice.clone(),
        language: selection.language.clone(),
        input: selection.input.clone(),
    })
}

/// One preset of the library of `application_id`; the Mac's input is not part of a preset.
pub fn microphone_preset(
    application_id: &str,
    id: &str,
    name: &str,
    selection: &MicrophoneSelection,
    pinned: bool,
    used_at: Option<f64>,
) -> api::MicrophonePreset {
    api::MicrophonePreset {
        id: id.to_owned(),
        name: name.to_owned(),
        selection: api::MicrophoneSelection {
            source: selection.source.clone(),
            application_id: application_id.to_owned(),
            path: selection.path.clone(),
            r#loop: selection.r#loop,
            text: selection.text.clone(),
            voice: selection.voice.clone(),
            language: selection.language.clone(),
            input: None,
        },
        pinned: Some(pinned),
        used_at,
    }
}

/// The driver's state from its status' wire text and the open simulators, as `(deviceId, name)`.
pub fn microphone_driver_state(
    status: &str,
    open_simulators: &[(&str, &str)],
    simulators_without_sound: &[(&str, &str)],
) -> TrailResult<api::MicrophoneDriverState> {
    let status = serde_json::from_value(status.into()).map_err(|_| {
        TrailError::new(TrailErrorCode::Internal, "A microphone value is not in the wire contract.")
            .detail("value", status)
    })?;
    let simulators = |list: &[(&str, &str)]| {
        list.iter()
            .map(|(device_id, name)| api::MicrophoneDriverSimulator {
                device_id: (*device_id).to_owned(),
                name: (*name).to_owned(),
            })
            .collect()
    };
    Ok(api::MicrophoneDriverState {
        status,
        open_simulators: simulators(open_simulators),
        simulators_without_sound: simulators(simulators_without_sound),
    })
}
