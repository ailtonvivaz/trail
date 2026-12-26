//! Where a point lives. The accessibility tree draws the UI the way the app does, rotated with the
//! device (a landscape app reports a 874×402 root), while the HID digitizer is always the portrait
//! panel. This is the one conversion between the two, used by the element tap and the hit test.

use trail_runtime::{DevicePhysicalOrientation, ScreenPoint, ScreenRect};

pub struct IosDeviceAxCoordinates;

impl IosDeviceAxCoordinates {
    /// A point normalized (0…1) in the UI's own space, as the snapshot's frames normalize, to the
    /// portrait panel space the HID digitizer wants. `held` is how the device is held:
    /// landscape-left rotates the UI counter-clockwise (`(1 − y, x)`), landscape-right clockwise
    /// (`(y, 1 − x)`). Upright, flat and unknown are the identity: an app that is portrait-only
    /// with the device on its side stays upright.
    pub fn panel_point(x: f64, y: f64, held: DevicePhysicalOrientation, ui_is_landscape: bool) -> (f64, f64) {
        if !ui_is_landscape {
            return (x, y);
        }
        match held {
            DevicePhysicalOrientation::LandscapeLeft => (1.0 - y, x),
            DevicePhysicalOrientation::LandscapeRight => (y, 1.0 - x),
            DevicePhysicalOrientation::Portrait
            | DevicePhysicalOrientation::PortraitUpsideDown
            | DevicePhysicalOrientation::FaceUp
            | DevicePhysicalOrientation::FaceDown
            | DevicePhysicalOrientation::Unknown => (x, y),
        }
    }

    /// The same conversion for a point in points of the UI viewport.
    pub fn panel_point_in_points(
        point: ScreenPoint,
        viewport: ScreenRect,
        held: DevicePhysicalOrientation,
    ) -> (f64, f64) {
        let width = viewport.width.max(1.0);
        let height = viewport.height.max(1.0);
        Self::panel_point(
            ((point.x - viewport.x) / width).clamp(0.0, 1.0),
            ((point.y - viewport.y) / height).clamp(0.0, 1.0),
            held,
            viewport.width > viewport.height,
        )
    }

    /// The inverse, for a hit test: a point of the panel (what a screenshot or the HID shows) to
    /// the UI space the accessibility service wants.
    pub fn ui_point(x: f64, y: f64, held: DevicePhysicalOrientation, ui_is_landscape: bool) -> (f64, f64) {
        if !ui_is_landscape {
            return (x, y);
        }
        match held {
            DevicePhysicalOrientation::LandscapeLeft => (y, 1.0 - x),
            DevicePhysicalOrientation::LandscapeRight => (1.0 - y, x),
            DevicePhysicalOrientation::Portrait
            | DevicePhysicalOrientation::PortraitUpsideDown
            | DevicePhysicalOrientation::FaceUp
            | DevicePhysicalOrientation::FaceDown
            | DevicePhysicalOrientation::Unknown => (x, y),
        }
    }
}
