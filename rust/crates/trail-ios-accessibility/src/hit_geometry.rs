//! Where a hit-test is addressed on the Simulator's displays.

use trail_runtime::{ScreenGeometry, ScreenPoint};

/// AXPTranslator's hit-test addresses the lit panel's native buffer in points: a foldable's
/// inner panel is portrait-native while its interface is landscape. Upright viewport points
/// (what callers and node frames use) are rotated back here.
pub(crate) fn hit_test_point(upright: ScreenPoint, geometry: &ScreenGeometry) -> (f64, f64) {
    let viewport = geometry.viewport_in_screen_points;
    let unchanged = (upright.x, upright.y);
    let Some(display) = geometry.display.filter(|display| display.content_rotation != 0) else { return unchanged };
    if !(viewport.width > 0.0 && viewport.height > 0.0 && geometry.scale > 0.0) {
        return unchanged;
    }
    let (u, v) = display
        .native_normalized((upright.x - viewport.x) / viewport.width, (upright.y - viewport.y) / viewport.height);
    (
        u * display.native_pixel_size.width as f64 / geometry.scale,
        v * display.native_pixel_size.height as f64 / geometry.scale,
    )
}

/// AXPTranslator's `0` names the main display, which on a foldable is the cover even while the
/// inner panel is lit; a multi-panel geometry names its lit panel's screen ID instead.
pub(crate) fn hit_test_display_id(geometry: &ScreenGeometry) -> u32 {
    geometry
        .display
        .filter(|display| display.is_foldable())
        .and_then(|display| u32::try_from(display.identifier).ok())
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use trail_runtime::{DevicePosture, ScreenDisplay, ScreenPixelSize, ScreenRect};

    use super::*;

    #[test]
    fn hit_tests_address_the_lit_panels_native_buffer_and_display() -> Result<(), trail_base::TrailError> {
        let unfolded = ScreenGeometry::new(
            ScreenRect::new(0.0, 0.0, 2852.0 / 3.0, 2006.0 / 3.0)?,
            Some(ScreenPixelSize::new(2852, 2006)?),
            3.0,
            None,
            Some(ScreenDisplay::new(3, 2, Some(DevicePosture::Unfolded), ScreenPixelSize::new(2006, 2852)?, 1)?),
            None,
        )?;
        assert_eq!(hit_test_display_id(&unfolded), 3);
        // Measured live: the reservation field centre, upright (475, 258), is hit at native
        // (258, 475) on the portrait-native inner panel.
        let (x, y) = hit_test_point(ScreenPoint::new(2852.0 / 6.0, 258.0)?, &unfolded);
        assert!((x - 258.0).abs() < 1e-6, "{x}");
        assert!((y - 2852.0 / 6.0).abs() < 1e-6, "{y}");

        let phone = ScreenGeometry::new(
            ScreenRect::new(0.0, 0.0, 402.0, 874.0)?,
            Some(ScreenPixelSize::new(1206, 2622)?),
            3.0,
            None,
            None,
            None,
        )?;
        assert_eq!(hit_test_display_id(&phone), 0);
        assert_eq!(hit_test_point(ScreenPoint::new(10.0, 20.0)?, &phone), (10.0, 20.0));
        Ok(())
    }
}
