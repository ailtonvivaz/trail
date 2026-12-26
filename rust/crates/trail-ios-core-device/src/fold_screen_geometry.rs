//! Upright geometry of a foldable's lit panel, from the device type's panel shape and the rotation
//! the guest reports for that panel.

use trail_base::TrailResult;
use trail_runtime::{
    DevicePhysicalOrientation, DevicePosture, ScreenDisplay, ScreenGeometry, ScreenPixelSize, ScreenRect,
};

use crate::display_report::IosCoreDeviceDisplayRotation;
use crate::screen_map::IosIntegratedPanelSpec;
use crate::single_display_turn::IosSingleDisplayTurn;

pub struct IosFoldScreenGeometry;

impl IosFoldScreenGeometry {
    pub fn geometry(
        spec: &IosIntegratedPanelSpec,
        posture: DevicePosture,
        panel_count: i64,
        rotation: IosCoreDeviceDisplayRotation,
        physical_orientation: Option<DevicePhysicalOrientation>,
    ) -> TrailResult<ScreenGeometry> {
        // The reported rotation is already relative to the panel's native buffer (its mounting
        // included). Measured on iPhone Duo (Xcode 27.2): the inner panel's wide interface reports
        // `rot90` over its tall 2007×2853 buffer, and a clockwise quarter turn of that buffer is
        // upright.
        let turns = IosSingleDisplayTurn::turns_for_rotation(rotation);
        let native = spec.native_pixel_size;
        let upright = if turns % 2 == 1 { ScreenPixelSize::new(native.height, native.width)? } else { native };
        ScreenGeometry::new(
            ScreenRect::new(0.0, 0.0, upright.width as f64 / spec.scale, upright.height as f64 / spec.scale)?,
            Some(upright),
            spec.scale,
            physical_orientation,
            Some(ScreenDisplay::new(spec.screen_id, panel_count, Some(posture), native, turns)?),
            None,
        )
    }
}
