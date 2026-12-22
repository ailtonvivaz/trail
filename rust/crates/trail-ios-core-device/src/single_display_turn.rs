//! How a single-display device is turned, as the host sees it: CoreDevice reports the interface's
//! rotation, and the orientation Trail last held the device in is the only host-side witness of a
//! turn the interface refused (an app locked to portrait, upside down on an iPhone).

use trail_base::TrailResult;
use trail_runtime::{DevicePhysicalOrientation, ScreenDisplay, ScreenGeometry, ScreenPixelSize, ScreenRect};

use crate::display_report::IosCoreDeviceDisplayRotation;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct IosSingleDisplayTurn {
    /// Clockwise quarter turns that bring the native buffer upright (CoreDevice `rot90` = 1).
    pub interface_turns: Option<i64>,
    pub screen_id: Option<i64>,
    /// Set by a turn Trail sent; dropped once the interface turns somewhere it does not stand for
    /// (the device was turned elsewhere, Device Hub or the guest).
    pub held: Option<DevicePhysicalOrientation>,
}

impl IosSingleDisplayTurn {
    /// A new interface rotation: a held orientation it contradicts is stale.
    pub fn reported(&mut self, turns: i64, screen_id: Option<i64>) {
        let previous = self.interface_turns;
        self.interface_turns = Some(turns);
        self.screen_id = screen_id;
        if let Some(held) = self.held
            && previous.is_some()
            && Self::turns_for_orientation(held) != Some(turns)
        {
            self.held = None;
        }
    }

    /// The physical orientation: held, else the one the interface stands for.
    pub fn physical_orientation(&self) -> Option<DevicePhysicalOrientation> {
        self.held.or_else(|| self.interface_turns.map(Self::orientation_for_turns))
    }

    /// `geometry` (the host seed, portrait) turned to the reported interface rotation, with the
    /// physical orientation; a geometry that already carries the guest's reading keeps it.
    pub fn applied(&self, geometry: ScreenGeometry) -> TrailResult<ScreenGeometry> {
        let physical = geometry.device_physical_orientation.or_else(|| self.physical_orientation());
        let (None, Some(turns), Some(native)) = (geometry.display, self.interface_turns, geometry.pixel_size) else {
            if physical == geometry.device_physical_orientation {
                return Ok(geometry);
            }
            return ScreenGeometry::new(
                geometry.viewport_in_screen_points,
                geometry.pixel_size,
                geometry.scale,
                physical,
                geometry.display,
                None,
            );
        };
        let upright = if turns % 2 == 1 { ScreenPixelSize::new(native.height, native.width)? } else { native };
        ScreenGeometry::new(
            ScreenRect::new(0.0, 0.0, upright.width as f64 / geometry.scale, upright.height as f64 / geometry.scale)?,
            Some(upright),
            geometry.scale,
            physical,
            Some(ScreenDisplay::new(self.screen_id.unwrap_or(1), 1, None, native, turns)?),
            None,
        )
    }

    pub fn turns_for_rotation(rotation: IosCoreDeviceDisplayRotation) -> i64 {
        match rotation {
            IosCoreDeviceDisplayRotation::Rot0 => 0,
            IosCoreDeviceDisplayRotation::Rot90 => 1,
            IosCoreDeviceDisplayRotation::Rot180 => 2,
            IosCoreDeviceDisplayRotation::Rot270 => 3,
        }
    }

    /// Measured on iPhone 18 Pro (Xcode 27.2): held landscape-right the interface reads `rot90`,
    /// landscape-left `rot270`.
    pub fn orientation_for_turns(turns: i64) -> DevicePhysicalOrientation {
        match turns {
            1 => DevicePhysicalOrientation::LandscapeRight,
            2 => DevicePhysicalOrientation::PortraitUpsideDown,
            3 => DevicePhysicalOrientation::LandscapeLeft,
            _ => DevicePhysicalOrientation::Portrait,
        }
    }

    pub fn turns_for_orientation(orientation: DevicePhysicalOrientation) -> Option<i64> {
        match orientation {
            DevicePhysicalOrientation::Portrait => Some(0),
            DevicePhysicalOrientation::LandscapeRight => Some(1),
            DevicePhysicalOrientation::PortraitUpsideDown => Some(2),
            DevicePhysicalOrientation::LandscapeLeft => Some(3),
            DevicePhysicalOrientation::FaceUp
            | DevicePhysicalOrientation::FaceDown
            | DevicePhysicalOrientation::Unknown => None,
        }
    }
}
