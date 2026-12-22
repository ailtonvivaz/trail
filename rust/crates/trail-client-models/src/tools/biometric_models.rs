//! The biometric sensor: its prompt, enrollment and match.

use serde::{Deserialize, Serialize};
use trail_api as api;

use crate::basics::{invalid_output, is_canonical_identifier, wire_metadata};
use crate::{ResponseMetadata, TrailClientError};

crate::wire_enum! {
    BiometricModality {
        Face => "face",
        Fingerprint => "fingerprint",
        Iris => "iris",
        Unknown => "unknown",
        None => "none",
    }
}

crate::wire_enum! {
    /// Why the biometric sensor is waiting: an app (or the system) asking the user to authenticate,
    /// or the device's own Settings enrolling a new one (Android: the user enrolling by hand). An
    /// enrollment takes touches of the finger being enrolled, never a match or a failure.
    BiometricPromptPurpose {
        Authentication => "authentication",
        Enrollment => "enrollment",
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct NormalizedRect {
    #[serde(serialize_with = "crate::numbers")]
    pub x: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub y: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub width: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub height: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BiometricPromptResult {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub active: bool,
    pub modality: BiometricModality,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub anchor: Option<NormalizedRect>,
    pub purpose: BiometricPromptPurpose,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct BiometricEnrollmentResult {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub enrolled: bool,
    /// The device's sensor: `face` (Face ID), `fingerprint` (Touch ID), `none`;
    /// absent when unknown.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sensor: Option<BiometricModality>,
    pub metadata: ResponseMetadata,
}

crate::wire_enum! {
    BiometricMatchOutcome {
        Match => "match",
        NonMatch => "non-match",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct BiometricMatchResult {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub outcome: BiometricMatchOutcome,
    pub metadata: ResponseMetadata,
}

/// The generation of an answer about a device and its Session.
fn response_generation(
    device_id: &str,
    session_id: &str,
    generation: i64,
    field: &str,
) -> Result<u64, TrailClientError> {
    u64::try_from(generation)
        .ok()
        .filter(|generation| {
            *generation > 0
                && is_canonical_identifier(device_id)
                && is_canonical_identifier(session_id)
        })
        .ok_or_else(|| invalid_output(field))
}

impl TryFrom<api::BiometricPromptResponse> for BiometricPromptResult {
    type Error = TrailClientError;

    fn try_from(source: api::BiometricPromptResponse) -> Result<Self, Self::Error> {
        let generation = response_generation(
            &source.device_id,
            &source.session_id,
            source.generation,
            "biometricPrompt",
        )?;
        let modality = BiometricModality::from_raw(source.modality.as_str())
            .filter(|modality| {
                source.active == (*modality != BiometricModality::None)
                    && (source.active || source.anchor.is_none())
            })
            .ok_or_else(|| invalid_output("biometricPrompt"))?;
        let anchor = source
            .anchor
            .map(|value| {
                let inside = value.x >= 0.0
                    && value.y >= 0.0
                    && value.width >= 0.0
                    && value.height >= 0.0
                    && value.x + value.width <= 1.000_001
                    && value.y + value.height <= 1.000_001;
                if inside {
                    Ok(NormalizedRect {
                        x: value.x,
                        y: value.y,
                        width: value.width,
                        height: value.height,
                    })
                } else {
                    Err(invalid_output("biometricPrompt.anchor"))
                }
            })
            .transpose()?;
        let purpose = match source.purpose {
            Some(api::BiometricPromptPurpose::Enrollment) => BiometricPromptPurpose::Enrollment,
            _ => BiometricPromptPurpose::Authentication,
        };
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            active: source.active,
            modality,
            anchor,
            purpose,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::BiometricEnrollmentResponse> for BiometricEnrollmentResult {
    type Error = TrailClientError;

    fn try_from(source: api::BiometricEnrollmentResponse) -> Result<Self, Self::Error> {
        let generation = response_generation(
            &source.device_id,
            &source.session_id,
            source.generation,
            "biometricEnrollment",
        )?;
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            enrolled: source.enrolled,
            sensor: source
                .sensor
                .and_then(|sensor| BiometricModality::from_raw(sensor.as_str())),
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::BiometricMatchResponse> for BiometricMatchResult {
    type Error = TrailClientError;

    fn try_from(source: api::BiometricMatchResponse) -> Result<Self, Self::Error> {
        let generation = response_generation(
            &source.device_id,
            &source.session_id,
            source.generation,
            "biometricMatch",
        )?;
        let outcome = BiometricMatchOutcome::from_raw(source.outcome.as_str())
            .ok_or_else(|| invalid_output("biometricMatch"))?;
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            outcome,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl From<BiometricMatchOutcome> for api::BiometricMatchOutcome {
    fn from(outcome: BiometricMatchOutcome) -> Self {
        match outcome {
            BiometricMatchOutcome::Match => Self::Match,
            BiometricMatchOutcome::NonMatch => Self::NonMatch,
        }
    }
}

#[cfg(test)]
mod tests {
    use serde_json::{Value, json};

    use super::*;

    fn prompt(active: bool, modality: &str, anchor: Value) -> api::BiometricPromptResponse {
        let mut value = json!({
            "deviceId": "ios-simulator:00008150-001A2B3C4D5E6F70", "sessionId": "s",
            "generation": 1, "active": active, "modality": modality,
            "metadata": {"protocolVersion": {"major": 0, "minor": 1}, "correlationId": "c"},
        });
        if !anchor.is_null() {
            value["anchor"] = anchor;
        }
        serde_json::from_value(value).expect("prompt response")
    }

    #[test]
    fn an_active_prompt_keeps_its_anchor_and_defaults_to_authentication() {
        let anchor = json!({"x": 0.25, "y": 0.5, "width": 0.5, "height": 0.5});
        let result =
            BiometricPromptResult::try_from(prompt(true, "face", anchor)).expect("valid prompt");
        assert_eq!(result.purpose, BiometricPromptPurpose::Authentication);
        assert_eq!(
            serde_json::to_string(&result.anchor).expect("json"),
            r#"{"x":0.25,"y":0.5,"width":0.5,"height":0.5}"#
        );
    }

    #[test]
    fn a_prompt_whose_activity_contradicts_its_modality_or_anchor_is_refused() {
        let anchor = json!({"x": 0, "y": 0, "width": 1, "height": 1});
        for response in [
            prompt(true, "none", Value::Null),
            prompt(false, "face", Value::Null),
            prompt(false, "none", anchor),
        ] {
            assert_eq!(
                BiometricPromptResult::try_from(response),
                Err(invalid_output("biometricPrompt"))
            );
        }
        let outside = json!({"x": 0.9, "y": 0, "width": 0.5, "height": 1});
        assert_eq!(
            BiometricPromptResult::try_from(prompt(true, "face", outside)),
            Err(invalid_output("biometricPrompt.anchor"))
        );
    }
}
