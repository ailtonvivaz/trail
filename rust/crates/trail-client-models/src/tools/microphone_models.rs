//! The simulated microphone: the source a device plays, its presets and the driver.

use serde::{Deserialize, Serialize};

use crate::{TrailClientError, TrailClientErrorCode, validate_resolved_device_id};

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct MicrophoneSelection {
    pub source: String,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(rename = "loop", skip_serializing_if = "Option::is_none")]
    pub r#loop: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub voice: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub language: Option<String>,
    /// The Mac's input a host source plays, by its ID; absent follows the Mac's default input.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input: Option<String>,
}

impl MicrophoneSelection {
    /// The most characters speech plays.
    pub const SPEECH_LIMIT: usize = 256;
}

/// The live level of one of the Mac's inputs (topic `microphoneInputLevel`), or why it cannot be read.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MicrophoneInputLevel {
    /// 0...1, ten readings a second.
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "crate::numbers")]
    pub level: Option<f64>,
    /// `microphone_permission_denied`, `input_gone` or `unavailable`.
    #[serde(rename = "unavailableReason", skip_serializing_if = "Option::is_none")]
    pub unavailable_reason: Option<String>,
}

/// One of the Mac's audio inputs, as macOS names it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MicrophoneInput {
    pub id: String,
    pub name: String,
}

crate::wire_enum! {
    MicrophoneDriverStatus {
        Installed => "installed",
        Missing => "missing",
        Outdated => "outdated",
        NotLoaded => "not_loaded",
    }
}

/// An open iOS Simulator, by device ID and name.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MicrophoneDriverSimulator {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    pub name: String,
}

/// Whether Trail Microphone, the virtual input simulators use for file and speech sources, is installed.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MicrophoneDriverState {
    pub status: MicrophoneDriverStatus,
    /// Open iOS simulators. Installing or removing the driver restarts Core Audio, which leaves each
    /// of them without sound until it restarts.
    #[serde(rename = "openSimulators")]
    pub open_simulators: Vec<MicrophoneDriverSimulator>,
    /// Open iOS simulators booted before Core Audio last restarted: no sound, and no simulated
    /// microphone, until they restart.
    #[serde(rename = "simulatorsWithoutSound")]
    pub simulators_without_sound: Vec<MicrophoneDriverSimulator>,
}

crate::wire_enum! {
    MicrophoneDriverAction {
        Install => "install",
        Remove => "remove",
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MicrophoneState {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "supportedSources")]
    pub supported_sources: Vec<String>,
    #[serde(rename = "unsupportedReason", skip_serializing_if = "Option::is_none")]
    pub unsupported_reason: Option<String>,
    pub source: String,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    pub injecting: bool,
    #[serde(rename = "completedRecordings", skip_serializing_if = "Option::is_none")]
    pub completed_recordings: Option<i64>,
    pub pending: bool,
    pub permission: String,
    pub history: Vec<MicrophoneEvent>,
    /// Measured audio level in 0...1, absent when no measurement is available.
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "crate::numbers")]
    pub level: Option<f64>,
    /// The source the device plays, with its fields; absent when off.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selection: Option<MicrophoneSelection>,
    /// Seconds of audio a file or speech source plays at each recording, its first silence included.
    #[serde(rename = "audioDuration", skip_serializing_if = "Option::is_none", serialize_with = "crate::numbers")]
    pub audio_duration: Option<f64>,
    /// The Mac's inputs a host source can play, when the device offers it.
    pub inputs: Vec<MicrophoneInput>,
    /// The input the Mac uses by default.
    #[serde(rename = "defaultInput", skip_serializing_if = "Option::is_none")]
    pub default_input: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MicrophoneEvent {
    pub source: String,
    pub kind: String,
    /// Seconds since the Unix epoch.
    #[serde(serialize_with = "crate::numbers")]
    pub timestamp: f64,
    /// Elapsed seconds for a completed injection.
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "crate::numbers")]
    pub duration: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(rename = "fileName", skip_serializing_if = "Option::is_none")]
    pub file_name: Option<String>,
}

// Reading the wire.

impl From<trail_api::MicrophoneSelection> for MicrophoneSelection {
    fn from(source: trail_api::MicrophoneSelection) -> Self {
        Self {
            source: source.source,
            application_id: Some(source.application_id),
            path: source.path,
            r#loop: source.r#loop,
            text: source.text,
            voice: source.voice,
            language: source.language,
            input: source.input,
        }
    }
}

impl MicrophoneSelection {
    /// The body that makes this the device's source.
    pub fn set_source_request(
        &self,
        device_id: impl Into<String>,
        client_kind: trail_api::ClientKind,
        client_instance_id: impl Into<String>,
    ) -> trail_api::MicrophoneSetSourceRequest {
        trail_api::MicrophoneSetSourceRequest {
            device_id: device_id.into(),
            client_kind,
            client_instance_id: client_instance_id.into(),
            source: self.source.clone(),
            application_id: self.application_id.clone(),
            path: self.path.clone(),
            r#loop: self.r#loop,
            text: self.text.clone(),
            voice: self.voice.clone(),
            language: self.language.clone(),
            input: self.input.clone(),
        }
    }
}

impl MicrophoneDriverAction {
    /// The body that installs or removes the driver. `confirmed_simulator_ids` are the ones shown
    /// at confirmation, so the daemon can reject a stale list.
    pub fn change_request(
        self,
        restart_simulators: bool,
        confirmed_simulator_ids: Option<Vec<String>>,
        client_kind: trail_api::ClientKind,
        client_instance_id: impl Into<String>,
    ) -> trail_api::MicrophoneDriverChangeRequest {
        trail_api::MicrophoneDriverChangeRequest {
            client_kind,
            client_instance_id: client_instance_id.into(),
            action: match self {
                Self::Install => trail_api::MicrophoneDriverChangeRequestAction::Install,
                Self::Remove => trail_api::MicrophoneDriverChangeRequestAction::Remove,
            },
            restart_simulators: restart_simulators.then_some(true),
            confirmed_simulator_ids,
        }
    }
}

impl TryFrom<trail_api::MicrophoneState> for MicrophoneState {
    type Error = TrailClientError;

    fn try_from(source: trail_api::MicrophoneState) -> Result<Self, TrailClientError> {
        validate_resolved_device_id(&source.device_id, "microphone")?;
        if source.completed_recordings.is_some_and(|count| count < 0 || source.source != "testSignal") {
            return Err(TrailClientError::new(
                TrailClientErrorCode::ProtocolMismatch,
                "The daemon returned an invalid recording count.",
            ));
        }
        if source.level.is_some_and(|level| !(0.0..=1.0).contains(&level)) {
            return Err(TrailClientError::new(
                TrailClientErrorCode::ProtocolMismatch,
                "The daemon returned an invalid microphone level.",
            ));
        }
        Ok(Self {
            device_id: source.device_id,
            supported_sources: source.supported_sources,
            unsupported_reason: source.unsupported_reason,
            source: source.source,
            application_id: source.application_id,
            injecting: source.injecting,
            completed_recordings: source.completed_recordings,
            pending: source.pending,
            permission: source.permission,
            history: source
                .history
                .into_iter()
                .map(|event| MicrophoneEvent {
                    source: event.source,
                    kind: event.kind,
                    timestamp: event.timestamp,
                    duration: event.duration,
                    text: event.text,
                    file_name: event.file_name,
                })
                .collect(),
            level: source.level,
            selection: source.selection.map(Into::into),
            audio_duration: source.audio_duration,
            inputs: source
                .inputs
                .unwrap_or_default()
                .into_iter()
                .map(|input| MicrophoneInput { id: input.id, name: input.name })
                .collect(),
            default_input: source.default_input,
        })
    }
}

impl From<trail_api::MicrophoneDriverState> for MicrophoneDriverState {
    fn from(source: trail_api::MicrophoneDriverState) -> Self {
        use trail_api::MicrophoneDriverStateStatus as Wire;
        let simulators = |list: Vec<trail_api::MicrophoneDriverSimulator>| {
            list.into_iter()
                .map(|simulator| MicrophoneDriverSimulator { device_id: simulator.device_id, name: simulator.name })
                .collect()
        };
        Self {
            status: match source.status {
                Wire::Installed => MicrophoneDriverStatus::Installed,
                Wire::Missing => MicrophoneDriverStatus::Missing,
                Wire::Outdated => MicrophoneDriverStatus::Outdated,
                Wire::NotLoaded => MicrophoneDriverStatus::NotLoaded,
            },
            open_simulators: simulators(source.open_simulators),
            simulators_without_sound: simulators(source.simulators_without_sound),
        }
    }
}

impl From<trail_api::MicrophoneInputLevel> for MicrophoneInputLevel {
    fn from(source: trail_api::MicrophoneInputLevel) -> Self {
        Self { level: source.level, unavailable_reason: source.unavailable_reason }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn state(level: Option<f64>) -> trail_api::MicrophoneState {
        trail_api::MicrophoneState {
            device_id: "ios:example".to_owned(),
            supported_sources: vec!["file".to_owned()],
            unsupported_reason: None,
            source: "file".to_owned(),
            application_id: Some("com.example.app".to_owned()),
            injecting: true,
            completed_recordings: None,
            pending: false,
            permission: "denied".to_owned(),
            history: vec![trail_api::MicrophoneEvent {
                source: "file".to_owned(),
                kind: "finished".to_owned(),
                timestamp: 9.25,
                duration: Some(0.5),
                text: None,
                file_name: Some("test.wav".to_owned()),
            }],
            level,
            selection: None,
            audio_duration: None,
            inputs: None,
            default_input: None,
        }
    }

    #[test]
    fn recording_counts_belong_only_to_a_fixed_app_input() {
        let mut reply = state(None);
        reply.completed_recordings = Some(1);
        assert!(MicrophoneState::try_from(reply.clone()).is_err());
        reply.source = "testSignal".into();
        reply.supported_sources.clear();
        reply.history.clear();
        let value = MicrophoneState::try_from(reply.clone()).unwrap();
        assert_eq!(serde_json::to_value(value).unwrap()["completedRecordings"], 1);
        reply.completed_recordings = Some(-1);
        assert!(MicrophoneState::try_from(reply).is_err());
    }

    #[test]
    fn a_finished_file_injection_keeps_its_duration_and_file_name() {
        let state = MicrophoneState::try_from(state(None)).unwrap();
        assert_eq!(state.history[0].duration, Some(0.5));
        assert_eq!(state.history[0].file_name.as_deref(), Some("test.wav"));
        assert!(state.inputs.is_empty());
        let printed = serde_json::to_value(&state).unwrap();
        assert_eq!(printed["deviceId"], "ios:example");
        assert_eq!(printed["inputs"], serde_json::json!([]));
        assert!(printed.get("level").is_none());
    }

    #[test]
    fn levels_outside_the_normalized_range_are_refused() {
        for level in [-0.01, 1.01] {
            let error = MicrophoneState::try_from(state(Some(level))).unwrap_err();
            assert_eq!(error.code, TrailClientErrorCode::ProtocolMismatch);
            assert_eq!(error.message, "The daemon returned an invalid microphone level.");
        }
    }

    #[test]
    fn a_speech_selection_keeps_its_target_voice_and_language() {
        let selection = MicrophoneSelection {
            source: "speech".to_owned(),
            application_id: Some("com.example.app".to_owned()),
            text: Some("Olá".to_owned()),
            voice: Some("test-voice".to_owned()),
            language: Some("pt-BR".to_owned()),
            ..MicrophoneSelection::default()
        };
        let request = selection.set_source_request("@started", trail_api::ClientKind::Cli, "test-set");
        assert_eq!(
            serde_json::to_value(request).unwrap(),
            serde_json::json!({
                "deviceId": "@started", "clientKind": "cli", "clientInstanceId": "test-set",
                "source": "speech", "applicationId": "com.example.app", "text": "Olá",
                "voice": "test-voice", "language": "pt-BR"
            })
        );
    }

    #[test]
    fn a_driver_change_sends_the_restart_choice_only_when_asked() {
        let install = MicrophoneDriverAction::Install.change_request(
            true,
            Some(vec!["ios-simulator:A".to_owned()]),
            trail_api::ClientKind::Cli,
            "test-install",
        );
        assert_eq!(install.restart_simulators, Some(true));
        let remove =
            MicrophoneDriverAction::Remove.change_request(false, None, trail_api::ClientKind::Cli, "test-remove");
        assert_eq!(remove.restart_simulators, None);
        assert_eq!(remove.confirmed_simulator_ids, None);
    }

    #[test]
    fn every_driver_status_reads_from_the_wire_under_the_same_value() {
        use trail_api::MicrophoneDriverStateStatus as Wire;
        for wire in [Wire::Installed, Wire::Missing, Wire::Outdated, Wire::NotLoaded] {
            let expected = serde_json::to_value(wire).unwrap();
            let state = MicrophoneDriverState::from(trail_api::MicrophoneDriverState {
                status: wire,
                open_simulators: Vec::new(),
                simulators_without_sound: Vec::new(),
            });
            assert_eq!(serde_json::to_value(state.status).unwrap(), expected);
        }
    }
}
