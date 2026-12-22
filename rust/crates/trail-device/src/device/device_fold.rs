//! The fold of a multi-panel device (iPhone Duo).

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{DevicePhysicalOrientation, DevicePosture, DeviceSessionConnection};

string_enum! {
    /// A named physical pose of a foldable device (Apple's iPhone Duo poses).
    ///
    /// A pose is the shape of the fold: a hinge angle and the panel the platform lights there. How
    /// the device is held is its orientation, apart from the pose: `open` held portrait shows the
    /// Duo's inner panel wide and held on its side tall. `tent` and `laptop` are put down on their
    /// side, so they turn the device to their own orientation unless the change asks for another;
    /// every other pose leaves the device held as it is.
    pub enum DevicePose {
        /// 0°: the cover is lit.
        Closed = "closed",
        /// Partly open and standing on its edges, hinge on top: the cover is lit, in landscape.
        Tent = "tent",
        /// Opened like a laptop, the lower half flat: the inner panel is lit, in landscape.
        Laptop = "laptop",
        /// Opened like a book: the inner panel is lit.
        Book = "book",
        /// Flat: the inner panel is lit.
        Open = "open",
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DevicePosePreset {
    pub hinge_angle_degrees: f64,
    /// The orientation the pose turns the device to; `None` leaves it held as it is.
    pub orientation: Option<DevicePhysicalOrientation>,
    /// The panel the platform lights in this pose.
    pub lit_panel: DevicePosture,
}

impl DevicePosePreset {
    /// Half the gap between the closest presets (laptop 110°, book 130°), minus margin.
    pub const MATCH_TOLERANCE_DEGREES: f64 = 6.0;

    /// A cover-lit pose above the closed angle is reached opening from the closed fold: the platform
    /// lights panels with hysteresis, so coming down from open keeps the inner panel lit until well
    /// below the angle.
    pub fn is_reached_from_closed(&self) -> bool {
        self.lit_panel == DevicePosture::Folded
            && self.hinge_angle_degrees > DeviceFoldTarget::FOLDED_ANGLE_DEGREES
    }
}

impl DevicePose {
    pub fn preset(self) -> DevicePosePreset {
        let (hinge_angle_degrees, orientation, lit_panel) = match self {
            Self::Closed => (0.0, None, DevicePosture::Folded),
            Self::Tent => (
                50.0,
                Some(DevicePhysicalOrientation::LandscapeLeft),
                DevicePosture::Folded,
            ),
            Self::Laptop => (
                110.0,
                Some(DevicePhysicalOrientation::LandscapeLeft),
                DevicePosture::Unfolded,
            ),
            Self::Book => (130.0, None, DevicePosture::Unfolded),
            Self::Open => (180.0, None, DevicePosture::Unfolded),
        };
        DevicePosePreset {
            hinge_angle_degrees,
            orientation,
            lit_panel,
        }
    }

    /// The pose whose preset the reading rests in: the hinge within
    /// `DevicePosePreset::MATCH_TOLERANCE_DEGREES` and the same lit panel, however the device is
    /// held. `None` without a hinge reading or between poses.
    pub fn matching(posture: DevicePosture, hinge_angle_degrees: Option<f64>) -> Option<Self> {
        let angle = hinge_angle_degrees?;
        Self::ALL.iter().copied().find(|pose| {
            let preset = pose.preset();
            preset.lit_panel == posture
                && (preset.hinge_angle_degrees - angle).abs()
                    <= DevicePosePreset::MATCH_TOLERANCE_DEGREES
        })
    }
}

/// `posture` names the lit panel and is the authority for geometry; the hinge angle is the sensor
/// reading the platform reports, `None` when the guest delivers no sample. The angle alone never
/// names the panel: the platform lights panels with hysteresis. `orientation` is the physical device
/// orientation: the one this Session set, else the one the platform reports for the lit panel;
/// `None` while unknown. `supported_poses` are the poses this device can hold, in `DevicePose`
/// order: a pose outside them is refused (`capability_unavailable`, `reason=pose_unreachable`), so a
/// client offers only these.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct DeviceFoldState {
    pub posture: DevicePosture,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hinge_angle_degrees: Option<f64>,
    pub display_identifier: i64,
    pub panel_count: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub orientation: Option<DevicePhysicalOrientation>,
    pub supported_poses: Vec<DevicePose>,
}

impl DeviceFoldState {
    pub fn new(
        posture: DevicePosture,
        hinge_angle_degrees: Option<f64>,
        display_identifier: i64,
        panel_count: i64,
        orientation: Option<DevicePhysicalOrientation>,
        supported_poses: &[DevicePose],
    ) -> TrailResult<Self> {
        if panel_count <= 1 || display_identifier < 0 {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "A fold state requires a multi-panel display identity.",
            ));
        }
        if let Some(angle) = hinge_angle_degrees
            && !(angle.is_finite() && (-1.0..=181.0).contains(&angle))
        {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The reported hinge angle is out of range.",
            ));
        }
        Ok(Self {
            posture,
            hinge_angle_degrees,
            display_identifier,
            panel_count,
            orientation,
            supported_poses: DevicePose::ALL
                .iter()
                .copied()
                .filter(|pose| supported_poses.contains(pose))
                .collect(),
        })
    }

    /// The named pose the device rests in, however it is held (`DevicePose::matching`).
    pub fn pose(&self) -> Option<DevicePose> {
        DevicePose::matching(self.posture, self.hinge_angle_degrees)
    }
}

/// Where an explicit fold change moves the hinge.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum DeviceFoldTarget {
    /// `Folded` closes the hinge (0°), `Unfolded` opens it flat (180°). The device orientation is
    /// left as it is. The change waits until the platform lights the matching panel.
    Posture(DevicePosture),
    /// A named pose: its hinge angle and, for a pose put down on its side, its device orientation.
    /// The change waits until the platform lights the pose's panel.
    Pose(DevicePose),
    /// Any angle in `0...180`. The platform decides which panel it lights.
    Angle(f64),
}

impl DeviceFoldTarget {
    pub const FOLDED_ANGLE_DEGREES: f64 = 0.0;
    pub const UNFOLDED_ANGLE_DEGREES: f64 = 180.0;

    pub fn angle_degrees(&self) -> f64 {
        match *self {
            Self::Posture(DevicePosture::Folded) => Self::FOLDED_ANGLE_DEGREES,
            Self::Posture(DevicePosture::Unfolded) => Self::UNFOLDED_ANGLE_DEGREES,
            Self::Pose(pose) => pose.preset().hinge_angle_degrees,
            Self::Angle(degrees) => degrees,
        }
    }

    pub fn expected_posture(&self) -> Option<DevicePosture> {
        match *self {
            Self::Posture(posture) => Some(posture),
            Self::Pose(pose) => Some(pose.preset().lit_panel),
            Self::Angle(_) => None,
        }
    }

    /// The physical orientation the change sets; `None` leaves it as it is.
    pub fn orientation(&self) -> Option<DevicePhysicalOrientation> {
        match self {
            Self::Pose(pose) => pose.preset().orientation,
            _ => None,
        }
    }

    /// True when the hinge must pass through the closed fold first (`is_reached_from_closed`).
    pub fn is_reached_from_closed(&self) -> bool {
        match self {
            Self::Pose(pose) => pose.preset().is_reached_from_closed(),
            _ => false,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
#[non_exhaustive]
pub struct DeviceFoldChangeRequest {
    pub target: DeviceFoldTarget,
    pub sweep_milliseconds: u64,
    /// The physical orientation the change leaves the device in: the one asked for, else the pose's
    /// own; `None` (a posture, an angle or a pose without one, with none asked) leaves it held as it
    /// is.
    pub orientation: Option<DevicePhysicalOrientation>,
}

impl DeviceFoldChangeRequest {
    /// Slower than Device Hub's ~800 ms: the 3D mirror plays the same sweep, and the guest's picture
    /// of the new pose arrives about as it ends.
    pub const DEFAULT_SWEEP_MILLISECONDS: u64 = 1_500;
    pub const MAXIMUM_SWEEP_MILLISECONDS: u64 = 5_000;

    pub fn new(
        target: DeviceFoldTarget,
        orientation: Option<DevicePhysicalOrientation>,
        sweep_milliseconds: u64,
    ) -> TrailResult<Self> {
        if let Some(asked) = orientation
            && !matches!(
                asked,
                DevicePhysicalOrientation::Portrait
                    | DevicePhysicalOrientation::PortraitUpsideDown
                    | DevicePhysicalOrientation::LandscapeLeft
                    | DevicePhysicalOrientation::LandscapeRight
            )
        {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A fold change holds the device upright or on its side only.",
            )
            .detail("orientation", asked.as_str()));
        }
        if let DeviceFoldTarget::Angle(degrees) = target {
            validate_hinge_angle(degrees)?;
        }
        if sweep_milliseconds > Self::MAXIMUM_SWEEP_MILLISECONDS {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The hinge sweep duration is longer than the supported bound.",
            )
            .detail(
                "maximumMilliseconds",
                Self::MAXIMUM_SWEEP_MILLISECONDS.to_string(),
            ));
        }
        Ok(Self {
            target,
            sweep_milliseconds,
            orientation: orientation.or_else(|| target.orientation()),
        })
    }
}

fn validate_hinge_angle(degrees: f64) -> TrailResult<()> {
    if degrees.is_finite() && (0.0..=180.0).contains(&degrees) {
        return Ok(());
    }
    Err(TrailError::new(
        TrailErrorCode::InvalidArgument,
        "The hinge angle must be within 0...180 degrees.",
    )
    .detail(
        "angleDegrees",
        if degrees.is_nan() {
            "nan".to_owned()
        } else {
            format!("{degrees:?}")
        },
    ))
}

/// A continuous drive of a foldable: the value is applied at once, with no sweep and no wait for a
/// panel to light (the guest lights panels with its own hysteresis). For live controls (a hinge
/// slider); poses and postures stay finite [`DeviceFoldChangeRequest`]s. Turning the device is not a
/// fold drive: every device turns through `DeviceOrientationConnection`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum DeviceFoldDrive {
    Hinge { degrees: f64 },
}

impl DeviceFoldDrive {
    pub fn validated(self) -> TrailResult<Self> {
        match self {
            Self::Hinge { degrees } => validate_hinge_angle(degrees)?,
        }
        Ok(self)
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceFoldReceipt {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub sequence: u64,
    pub before: DeviceFoldState,
    /// When the target named a panel (posture or pose), the platform lit it: a change whose panel
    /// does not light in time fails `timeout` instead.
    pub after: DeviceFoldState,
    pub duration_nanoseconds: u64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DeviceFoldObservation {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub state: DeviceFoldState,
}

/// Platform capability of a Session whose device may fold. Reading on a single-panel device and
/// changing the fold there fail `capability_unavailable`.
#[async_trait]
pub trait DeviceFoldConnection: DeviceSessionConnection {
    async fn fold_state(&self) -> TrailResult<DeviceFoldState>;

    /// Moves the hinge (and, for a pose, sets the device orientation). Explicit only; the Runtime
    /// never folds a device implicitly. Fails `timeout` when a named panel does not light in time.
    async fn change_fold(&self, request: DeviceFoldChangeRequest) -> TrailResult<DeviceFoldState>;

    /// Applies a continuous drive at once and returns without waiting for the guest to react.
    async fn drive_fold(&self, drive: DeviceFoldDrive) -> TrailResult<()>;
}
