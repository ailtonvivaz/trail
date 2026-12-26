use crate::location_place::LocationPlace;
use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct LocationCoordinates {
    pub latitude: f64,
    pub longitude: f64,
}

impl LocationCoordinates {
    pub fn new(latitude: f64, longitude: f64) -> TrailResult<Self> {
        if !latitude.is_finite() || !(-90.0..=90.0).contains(&latitude) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Latitude must be finite and between -90 and 90 degrees.",
            )
            .detail("field", "latitude"));
        }
        if !longitude.is_finite() || !(-180.0..=180.0).contains(&longitude) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Longitude must be finite and between -180 and 180 degrees.",
            )
            .detail("field", "longitude"));
        }
        Ok(Self { latitude, longitude })
    }

    /// Between two valid points, so valid too.
    pub(crate) fn between(start: Self, end: Self, fraction: f64) -> Self {
        Self {
            latitude: start.latitude + (end.latitude - start.latitude) * fraction,
            longitude: start.longitude + (end.longitude - start.longitude) * fraction,
        }
    }

    /// Equal within about a centimetre: a device stores the fix as a double of its own.
    pub(crate) fn is_same_place(self, other: Self) -> bool {
        (self.latitude - other.latitude).abs() < 1e-7 && (self.longitude - other.longitude).abs() < 1e-7
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LocationMutation {
    Set,
    Clear,
}

impl LocationMutation {
    pub const ALL: [Self; 2] = [Self::Set, Self::Clear];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Set => "set",
            Self::Clear => "clear",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LocationAppliedProvenance {
    Direct,
    Trip,
}

impl LocationAppliedProvenance {
    pub const ALL: [Self; 2] = [Self::Direct, Self::Trip];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Direct => "direct",
            Self::Trip => "trip",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LocationAppliedState {
    Set {
        coordinates: LocationCoordinates,
        provenance: LocationAppliedProvenance,
        revision: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        place: Option<LocationPlace>,
    },
    Cleared {
        provenance: LocationAppliedProvenance,
        revision: u64,
    },
}

impl LocationAppliedState {
    pub fn provenance(&self) -> LocationAppliedProvenance {
        match self {
            Self::Set { provenance, .. } | Self::Cleared { provenance, .. } => *provenance,
        }
    }

    pub fn revision(&self) -> u64 {
        match self {
            Self::Set { revision, .. } | Self::Cleared { revision, .. } => *revision,
        }
    }

    pub fn coordinates(&self) -> Option<LocationCoordinates> {
        match self {
            Self::Set { coordinates, .. } => Some(*coordinates),
            Self::Cleared { .. } => None,
        }
    }

    /// The place the state is titled with: set by a teleport to a place and by arrival at a trip's
    /// destination; `None` for a bare point, a trip step, a stop or a cleared state.
    pub fn place(&self) -> Option<&LocationPlace> {
        match self {
            Self::Set { place, .. } => place.as_ref(),
            Self::Cleared { .. } => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LocationMutationResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub mutation: LocationMutation,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub coordinates: Option<LocationCoordinates>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LocationReadbackResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub state: LocationAppliedState,
}
