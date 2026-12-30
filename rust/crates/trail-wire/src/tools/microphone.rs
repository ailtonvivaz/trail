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
        completed_recordings: state.completed_recordings,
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

#[cfg(test)]
mod tests {
    use serde_json::{Value, json};
    use trail_runtime::MicrophoneEvent;
    use trail_tools::MicrophoneInput;

    use super::*;

    const DEVICE: &str = "ios-simulator:00008150-001A2B3C4D5E6F70";
    const APP: &str = "com.example.app";

    fn wire<T: serde::Serialize>(value: T) -> Value {
        serde_json::to_value(value).unwrap()
    }

    fn speech() -> MicrophoneSelection {
        let mut selection = MicrophoneSelection::of("speech", Some(APP));
        selection.text = Some("Hello".to_owned());
        selection
    }

    fn state() -> MicrophoneState {
        MicrophoneState {
            device_id: DEVICE.to_owned(),
            supported_sources: vec!["silence".to_owned(), "speech".to_owned()],
            unsupported_reason: None,
            source: "speech".to_owned(),
            application_id: Some(APP.to_owned()),
            injecting: true,
            completed_recordings: None,
            pending: false,
            permission: "authorized".to_owned(),
            history: vec![MicrophoneEvent {
                source: "file".to_owned(),
                kind: "finished".to_owned(),
                timestamp: 42.0,
                duration: Some(1.0),
                text: None,
                file_name: Some("test.wav".to_owned()),
            }],
            level: Some(0.5),
            selection: Some(speech()),
            audio_duration: Some(2.0),
            inputs: vec![MicrophoneInput { id: "built-in".to_owned(), name: "Built-in".to_owned() }],
            default_input: Some("built-in".to_owned()),
        }
    }

    #[test]
    fn a_state_keeps_its_selection_history_and_inputs() {
        let value = wire(microphone_state(&state()).unwrap());

        assert_eq!(value["deviceId"], DEVICE);
        assert_eq!(value["supportedSources"], json!(["silence", "speech"]));
        assert_eq!(value["source"], "speech");
        assert_eq!(value["applicationId"], APP);
        assert_eq!(value["injecting"], true);
        assert_eq!(value["selection"], json!({ "source": "speech", "applicationId": APP, "text": "Hello" }));
        assert_eq!(value["history"][0]["kind"], "finished");
        assert_eq!(value["history"][0]["fileName"], "test.wav");
        assert_eq!(value["inputs"], json!([{ "id": "built-in", "name": "Built-in" }]));
        assert_eq!(value["defaultInput"], "built-in");
        assert_eq!(value.get("unsupportedReason"), None);
    }

    #[test]
    fn a_state_lists_at_most_64_inputs() {
        let mut many = state();
        many.inputs =
            (0..80).map(|index| MicrophoneInput { id: index.to_string(), name: format!("Input {index}") }).collect();

        let value = wire(microphone_state(&many).unwrap());

        assert_eq!(value["inputs"].as_array().unwrap().len(), 64);
    }

    #[test]
    fn a_selection_without_an_app_stays_off_the_wire() {
        assert!(microphone_selection(&MicrophoneSelection::of("silence", None)).is_none());
    }

    #[test]
    fn a_preset_names_its_app_and_leaves_out_the_input() {
        let mut selection = speech();
        selection.input = Some("built-in".to_owned());

        let value = wire(microphone_preset(APP, "greeting", "Greeting", &selection, true, None));

        assert_eq!(value["selection"], json!({ "source": "speech", "applicationId": APP, "text": "Hello" }));
        assert_eq!(value["pinned"], true);
    }

    #[test]
    fn the_driver_state_carries_its_status_and_the_open_simulators() {
        let open = [(DEVICE, "iPhone")];

        let value = wire(microphone_driver_state("not_loaded", &open, &[]).unwrap());

        assert_eq!(value["status"], "not_loaded");
        assert_eq!(value["openSimulators"], json!([{ "deviceId": DEVICE, "name": "iPhone" }]));
        assert_eq!(value["simulatorsWithoutSound"], json!([]));
    }

    #[test]
    fn a_driver_status_outside_the_contract_is_an_internal_error() {
        let error = microphone_driver_state("notLoaded", &[], &[]).unwrap_err();

        assert_eq!(error.code, TrailErrorCode::Internal);
        assert_eq!(error.detail_value("value"), Some("notLoaded"));
    }
}
