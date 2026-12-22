//! A foldable Emulator's physical model: hinge, posture and device rotation.

use async_trait::async_trait;
use trail_base::{ThrowingEventStream, TrailError, TrailResult};

/// A foldable's posture as the Emulator's physical model holds it (`Posture.PostureValue`). The
/// Emulator derives it from the hinge angle through the AVD's posture ranges (Pixel Fold:
/// 0–30° closed, 30–150° half opened, 150–180° opened).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidEmulatorPosture {
    Closed,
    HalfOpened,
    Opened,
    /// Fold-out devices only (the generic 8" profile).
    Flipped,
    Tent,
}

impl AndroidEmulatorPosture {
    pub const ALL: [Self; 5] = [Self::Closed, Self::HalfOpened, Self::Opened, Self::Flipped, Self::Tent];
}

/// The device's rotation in degrees around x, y and z, as the Emulator's physical model holds it.
/// This is the PHYSICAL orientation (what the accelerometer reports), read on the host without the
/// guest's lag; the interface rotation the guest chose is a separate fact.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AndroidEmulatorRotation {
    pub x: f64,
    pub y: f64,
    pub z: f64,
}

/// The calls a Session makes on a foldable Emulator's physical model.
#[async_trait]
pub trait AndroidEmulatorFoldControlling: Send + Sync {
    /// Hinge 0 in degrees, exactly as last set (no sensor noise or delay).
    async fn hinge_angle(&self) -> TrailResult<f64>;
    /// Applies the angle at once (`STEP`): a sweep is the caller sending successive angles, so the
    /// curve is Trail's and not the Emulator's smoothing.
    async fn set_hinge_angle(&self, degrees: f64) -> TrailResult<()>;
    /// `None` when the model reports no posture (a device without a hinge).
    async fn posture(&self) -> TrailResult<Option<AndroidEmulatorPosture>>;
    async fn set_posture(&self, posture: AndroidEmulatorPosture) -> TrailResult<()>;
    async fn rotation(&self) -> TrailResult<AndroidEmulatorRotation>;
    async fn set_rotation(&self, rotation: AndroidEmulatorRotation) -> TrailResult<()>;
    /// The current posture on subscription, then every change — including changes made outside
    /// Trail (the Emulator's own window, another client). Ends when the connection closes.
    fn posture_changes(&self) -> ThrowingEventStream<Option<AndroidEmulatorPosture>, TrailError>;
}
