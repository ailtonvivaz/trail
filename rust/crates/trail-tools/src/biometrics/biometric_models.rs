//! Biometric prompts, enrollment and matches.

use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

use crate::wire;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum BiometricModality {
    Face,
    Fingerprint,
    Iris,
    Unknown,
    None,
}

impl BiometricModality {
    pub const ALL: [Self; 5] = [
        Self::Face,
        Self::Fingerprint,
        Self::Iris,
        Self::Unknown,
        Self::None,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Face => "face",
            Self::Fingerprint => "fingerprint",
            Self::Iris => "iris",
            Self::Unknown => "unknown",
            Self::None => "none",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

/// Why the biometric sensor is waiting: an app (or the system) asking the user to authenticate,
/// or the device's own Settings enrolling a new one (Android: the user enrolling by hand). An
/// enrollment takes touches of the finger being enrolled, never a match or a failure.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum BiometricPromptPurpose {
    #[default]
    Authentication,
    Enrollment,
}

impl BiometricPromptPurpose {
    pub const ALL: [Self; 2] = [Self::Authentication, Self::Enrollment];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Authentication => "authentication",
            Self::Enrollment => "enrollment",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct NormalizedRect {
    #[serde(serialize_with = "wire::number")]
    pub x: f64,
    #[serde(serialize_with = "wire::number")]
    pub y: f64,
    #[serde(serialize_with = "wire::number")]
    pub width: f64,
    #[serde(serialize_with = "wire::number")]
    pub height: f64,
}

impl NormalizedRect {
    pub fn new(x: f64, y: f64, width: f64, height: f64) -> TrailResult<Self> {
        let unit = |value: f64| (0.0..=1.0).contains(&value);
        if !([x, y, width, height].into_iter().all(unit)
            && x + width <= 1.000_001
            && y + height <= 1.000_001)
        {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "Normalized rectangles must remain inside the unit screen.",
            ));
        }
        Ok(Self {
            x,
            y,
            width,
            height,
        })
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct BiometricPromptProviderPayload {
    pub active: bool,
    pub modality: BiometricModality,
    pub anchor: Option<NormalizedRect>,
    pub purpose: BiometricPromptPurpose,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BiometricPromptResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub active: bool,
    pub modality: BiometricModality,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub anchor: Option<NormalizedRect>,
    pub purpose: BiometricPromptPurpose,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct BiometricEnrollmentResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub enrolled: bool,
    /// The device's sensor: `face` (Face ID), `fingerprint` (Touch ID), `none`; `None` when
    /// unknown.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sensor: Option<BiometricModality>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum BiometricMatchOutcome {
    #[serde(rename = "match")]
    Match,
    #[serde(rename = "non-match")]
    NonMatch,
}

impl BiometricMatchOutcome {
    pub const ALL: [Self; 2] = [Self::Match, Self::NonMatch];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Match => "match",
            Self::NonMatch => "non-match",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct BiometricMatchResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub outcome: BiometricMatchOutcome,
}
