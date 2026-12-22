//! Biometric prompt, enrollment and match.

use trail_api as api;
use trail_base::TrailResult;
use trail_tools::{
    BiometricEnrollmentResult, BiometricMatchOutcome, BiometricMatchResult, BiometricModality,
    BiometricPromptPurpose, BiometricPromptResult,
};

use crate::core::{exact_int, metadata};

same_names!(pub fn biometric_match_outcome(api::BiometricMatchOutcome) -> BiometricMatchOutcome {
    Match, NonMatch,
});
same_names!(fn outcome_wire(BiometricMatchOutcome) -> api::BiometricMatchOutcome {
    Match, NonMatch,
});
same_names!(fn modality_wire(BiometricModality) -> api::BiometricModality {
    Face, Fingerprint, Iris, Unknown, None,
});

pub fn biometric_prompt(
    source: &BiometricPromptResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::BiometricPromptResponse> {
    Ok(api::BiometricPromptResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        active: source.active,
        modality: modality_wire(source.modality),
        anchor: source.anchor.as_ref().map(|anchor| api::NormalizedRect {
            x: anchor.x,
            y: anchor.y,
            width: anchor.width,
            height: anchor.height,
        }),
        purpose: (source.purpose == BiometricPromptPurpose::Enrollment)
            .then_some(api::BiometricPromptPurpose::Enrollment),
        metadata: metadata(correlation_id, version),
    })
}

pub fn biometric_enrollment(
    source: &BiometricEnrollmentResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::BiometricEnrollmentResponse> {
    Ok(api::BiometricEnrollmentResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        enrolled: source.enrolled,
        sensor: source.sensor.map(modality_wire),
        metadata: metadata(correlation_id, version),
    })
}

pub fn biometric_match(
    source: &BiometricMatchResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::BiometricMatchResponse> {
    Ok(api::BiometricMatchResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        outcome: outcome_wire(source.outcome),
        metadata: metadata(correlation_id, version),
    })
}
