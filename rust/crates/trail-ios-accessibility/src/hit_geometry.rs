//! Where a hit-test is addressed on the Simulator's displays.

use trail_runtime::{ScreenGeometry, ScreenPoint, ScreenRect};

/// AXPTranslator can report the application in the panel's native orientation even when the
/// controls are already upright. Only a full-panel application at the viewport origin qualifies.
pub(crate) fn upright_frame(role: Option<&str>, frame: ScreenRect, geometry: &ScreenGeometry) -> ScreenRect {
    let viewport = geometry.viewport_in_screen_points;
    if role == Some("AXApplication")
        && geometry.display.is_some_and(|display| display.is_foldable() && display.content_rotation % 2 == 1)
        && frame.x == viewport.x
        && frame.y == viewport.y
        && frame.width == viewport.height
        && frame.height == viewport.width
    {
        return viewport;
    }
    frame
}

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
    use trail_runtime::{DevicePosture, ScreenDisplay, ScreenPixelSize};

    use super::*;

    #[test]
    fn a_rotated_panel_only_corrects_the_full_native_application_frame() -> Result<(), trail_base::TrailError> {
        let native = ScreenRect::new(0.0, 0.0, 669.0, 951.0)?;
        let viewport = ScreenRect::new(0.0, 0.0, 951.0, 669.0)?;
        let partial = ScreenRect::new(0.0, 0.0, 320.0, 669.0)?;
        let app = Some("AXApplication");
        for rotation in [1, 3] {
            let geometry = ScreenGeometry::new(
                viewport,
                Some(ScreenPixelSize::new(2853, 2007)?),
                3.0,
                None,
                Some(ScreenDisplay::new(
                    3,
                    2,
                    Some(DevicePosture::Unfolded),
                    ScreenPixelSize::new(2007, 2853)?,
                    rotation,
                )?),
                None,
            )?;
            assert_eq!(upright_frame(app, native, &geometry), viewport);
            assert_eq!(upright_frame(app, viewport, &geometry), viewport);
            assert_eq!(upright_frame(app, partial, &geometry), partial);
            assert_eq!(upright_frame(Some("AXGroup"), native, &geometry), native);
        }
        let phone = ScreenGeometry::new(viewport, None, 3.0, None, None, None)?;
        assert_eq!(upright_frame(app, native, &phone), native);
        Ok(())
    }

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
