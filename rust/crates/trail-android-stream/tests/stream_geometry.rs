//! The geometry a stream declares for its video, against the device's declared one.

use trail_android::single_display;
use trail_android_stream::AndroidStreamGeometry;
use trail_runtime::{DevicePhysicalOrientation, ScreenCornerRadii, ScreenGeometry, ScreenPixelSize, ScreenRect};

fn size(width: i64, height: i64) -> ScreenPixelSize {
    ScreenPixelSize::new(width, height).unwrap()
}

/// A panel at its density (390 dpi).
fn panel(width: i64, height: i64) -> ScreenGeometry {
    let scale = 390.0 / 160.0;
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, width as f64 / scale, height as f64 / scale).unwrap(),
        Some(size(width, height)),
        scale,
        None,
        None,
        None,
    )
    .unwrap()
}

#[test]
fn a_video_with_its_sides_rounded_to_even_pixels_is_the_live_panels_shape() {
    let cover = panel(1_080, 2_364);

    assert!(AndroidStreamGeometry::same_shape(&cover, 730, 1_600));
    assert!(AndroidStreamGeometry::same_shape(&cover, 1_080, 2_364));
}

#[test]
fn another_panel_or_the_panel_turned_is_not_the_same_shape() {
    let cover = panel(1_080, 2_364);
    let inner = panel(2_076, 2_152);

    assert!(!AndroidStreamGeometry::same_shape(&inner, 730, 1_600));
    assert!(!AndroidStreamGeometry::same_shape(&cover, 1_600, 730));
}

#[test]
fn a_rounded_cover_video_still_opens_a_geometry_with_its_viewport_from_the_video() {
    let cover = panel(1_080, 2_364);

    let encoded = AndroidStreamGeometry::encoded(730, 1_600, &cover).unwrap();

    assert_eq!(encoded.pixel_size, Some(size(730, 1_600)));
    assert!((encoded.viewport_in_screen_points.width - cover.viewport_in_screen_points.width).abs() < 1e-9);
    assert!((encoded.viewport_in_screen_points.height - cover.viewport_in_screen_points.height).abs() < 2.0);
}

#[test]
fn corner_radii_survive_the_display_turn_the_natural_panel_and_the_encoded_stream() {
    let radii = ScreenCornerRadii::new(10.0, 20.0, 30.0, 40.0).unwrap();
    let landscape = ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 2_400.0 / 2.625, 1_080.0 / 2.625).unwrap(),
        Some(size(2_400, 1_080)),
        2.625,
        Some(DevicePhysicalOrientation::Portrait),
        None,
        Some(radii),
    )
    .unwrap();

    let turned = single_display::geometry(&landscape, 1, None).unwrap();

    assert_eq!(turned.corner_radii, Some(radii));
    // The panel at rest is the upright picture turned back by the content rotation (3 clockwise).
    let natural = single_display::natural(&turned).unwrap();
    assert_eq!(natural.corner_radii, Some(radii.turned(-3)));
    // An encoded stream resamples the pixels, so the radii scale with them.
    let encoded = AndroidStreamGeometry::encoded(1_200, 540, &turned).unwrap();
    assert_eq!(encoded.corner_radii, Some(ScreenCornerRadii::new(5.0, 10.0, 15.0, 20.0).unwrap()));
    assert_eq!(single_display::without_display(&turned).unwrap().corner_radii, Some(radii));
}
