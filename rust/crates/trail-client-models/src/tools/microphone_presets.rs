//! The microphone sources kept for an app, and their wire form.

use serde::{Deserialize, Serialize};

use crate::{MicrophoneSelection, TrailClientError, TrailClientErrorCode, TrailErrorDetail};

/// A source kept for an app: pinned until deleted, or one of the few the app heard most recently\n(unpinned, recorded and named by the daemon).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MicrophonePreset {
    /// Send an empty identifier when creating a new preset.
    pub id: String,
    pub name: String,
    pub selection: MicrophoneSelection,
    pub pinned: bool,
    /// When the app last heard it, in seconds since the Unix epoch.
    #[serde(
        rename = "usedAt",
        skip_serializing_if = "Option::is_none",
        serialize_with = "crate::numbers"
    )]
    pub used_at: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MicrophonePresetCollection {
    #[serde(rename = "applicationId")]
    pub application_id: String,
    pub presets: Vec<MicrophonePreset>,
}

impl TryFrom<&MicrophonePreset> for trail_api::MicrophonePreset {
    type Error = TrailClientError;

    /// The body that saves the preset. A preset belongs to an app.
    fn try_from(preset: &MicrophonePreset) -> Result<Self, TrailClientError> {
        let selection = &preset.selection;
        let Some(application_id) = selection.application_id.clone().filter(|id| !id.is_empty())
        else {
            return Err(TrailClientError::new(
                TrailClientErrorCode::InvalidArgument,
                "Choose an app for the microphone preset.",
            )
            .with_details(vec![TrailErrorDetail::new("field", "applicationId")]));
        };
        Ok(Self {
            id: preset.id.clone(),
            name: preset.name.clone(),
            selection: trail_api::MicrophoneSelection {
                source: selection.source.clone(),
                application_id,
                path: selection.path.clone(),
                r#loop: selection.r#loop,
                text: selection.text.clone(),
                voice: selection.voice.clone(),
                language: selection.language.clone(),
                input: None,
            },
            pinned: Some(preset.pinned),
            used_at: None,
        })
    }
}

impl MicrophonePresetCollection {
    /// Reads the presets asked for `application_id`, refusing another app's.
    pub fn from_wire(
        source: trail_api::MicrophonePresetCollection,
        application_id: &str,
    ) -> Result<Self, TrailClientError> {
        if source.application_id != application_id
            || source
                .presets
                .iter()
                .any(|preset| preset.selection.application_id != application_id)
        {
            return Err(TrailClientError::new(
                TrailClientErrorCode::ProtocolMismatch,
                "The daemon returned microphone presets for another app.",
            ));
        }
        Ok(Self {
            application_id: application_id.to_owned(),
            presets: source
                .presets
                .into_iter()
                .map(|preset| {
                    let mut selection = MicrophoneSelection::from(preset.selection);
                    selection.input = None;
                    MicrophonePreset {
                        id: preset.id,
                        name: preset.name,
                        selection,
                        pinned: preset.pinned.unwrap_or(true),
                        used_at: preset.used_at,
                    }
                })
                .collect(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn saving_a_loop_sends_the_preset_and_reads_the_collection_back() {
        let preset = MicrophonePreset {
            id: String::new(),
            name: "Loop".to_owned(),
            selection: MicrophoneSelection {
                source: "file".to_owned(),
                application_id: Some("com.example.app".to_owned()),
                path: Some("/tmp/test.wav".to_owned()),
                r#loop: Some(true),
                ..MicrophoneSelection::default()
            },
            pinned: true,
            used_at: None,
        };
        let request = trail_api::MicrophonePreset::try_from(&preset).unwrap();
        assert_eq!(
            serde_json::to_value(&request).unwrap(),
            serde_json::json!({
                "id": "", "name": "Loop", "pinned": true,
                "selection": {
                    "source": "file", "applicationId": "com.example.app",
                    "path": "/tmp/test.wav", "loop": true
                }
            })
        );
        let collection = MicrophonePresetCollection::from_wire(
            trail_api::MicrophonePresetCollection {
                application_id: "com.example.app".to_owned(),
                presets: vec![trail_api::MicrophonePreset {
                    id: "preset-1".to_owned(),
                    ..request
                }],
            },
            "com.example.app",
        )
        .unwrap();
        assert_eq!(
            collection.presets,
            vec![MicrophonePreset {
                id: "preset-1".to_owned(),
                ..preset
            }]
        );
    }

    #[test]
    fn a_preset_without_an_app_is_not_sent() {
        let preset = MicrophonePreset {
            id: String::new(),
            name: "Loop".to_owned(),
            selection: MicrophoneSelection::default(),
            pinned: true,
            used_at: None,
        };
        let error = trail_api::MicrophonePreset::try_from(&preset).unwrap_err();
        assert_eq!(error.message, "Choose an app for the microphone preset.");
        assert_eq!(error.detail("field"), Some("applicationId"));
    }

    #[test]
    fn an_app_cannot_receive_another_apps_presets() {
        let source = trail_api::MicrophonePresetCollection {
            application_id: "com.example.app".to_owned(),
            presets: vec![trail_api::MicrophonePreset {
                id: "preset-1".to_owned(),
                name: "Greeting".to_owned(),
                selection: trail_api::MicrophoneSelection {
                    source: "speech".to_owned(),
                    application_id: "com.example.other".to_owned(),
                    path: None,
                    r#loop: None,
                    text: Some("Hello".to_owned()),
                    voice: None,
                    language: None,
                    input: None,
                },
                pinned: None,
                used_at: None,
            }],
        };
        let error = MicrophonePresetCollection::from_wire(source, "com.example.app").unwrap_err();
        assert_eq!(
            error.message,
            "The daemon returned microphone presets for another app."
        );
    }
}
