//! The display of a single-panel device, as its geometry reports it.

use trail_android::single_display;
use trail_base::TrailError;
use trail_runtime::{
    DevicePhysicalOrientation, ScreenGeometry, ScreenOrientation, ScreenPixelSize, ScreenRect,
};

fn size(width: i64, height: i64) -> ScreenPixelSize {
    ScreenPixelSize::new(width, height).unwrap()
}

fn upright(width: i64, height: i64) -> ScreenGeometry {
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, width as f64 / 2.625, height as f64 / 2.625).unwrap(),
        Some(size(width, height)),
        2.625,
        Some(DevicePhysicalOrientation::Portrait),
        None,
        None,
    )
    .unwrap()
}

#[test]
fn each_surface_rotation_gives_the_native_buffer_and_the_turn_that_brings_it_upright() {
    let native = size(1_080, 2_400);
    let landscape = size(2_400, 1_080);
    for (surface, pixels, turns) in [(0, native, 0), (1, landscape, 3), (2, native, 2), (3, landscape, 1)] {
        let display = single_display::display(pixels, surface, None).unwrap();

        assert_eq!(display.native_pixel_size, native);
        assert_eq!(display.content_rotation, turns);
        assert_eq!(display.panel_count, 1);
        assert!(!display.is_foldable());
    }
    let refused: Result<_, TrailError> = single_display::display(native, 4, None);
    assert!(refused.is_err());
}

#[test]
fn the_shell_is_resolved_for_the_panel_at_rest_whatever_the_interfaces_turn() {
    // An app that keeps landscape on a device held in portrait.
    let turned = single_display::geometry(&upright(2_400, 1_080), 1, None).unwrap();

    let natural = single_display::natural(&turned).unwrap();

    assert_eq!(natural.pixel_size, Some(size(1_080, 2_400)));
    assert_eq!(natural.orientation, ScreenOrientation::Portrait);
    assert_eq!(natural.display.map(|display| display.content_rotation), Some(0));
    assert_eq!(natural.device_physical_orientation, Some(DevicePhysicalOrientation::Portrait));

    // Unturned, or without a display, the geometry stays as it is.
    let unturned = single_display::geometry(&upright(1_080, 2_400), 0, None).unwrap();
    assert_eq!(single_display::natural(&unturned).unwrap(), unturned);
    let bare = upright(2_400, 1_080);
    assert_eq!(single_display::natural(&bare).unwrap(), bare);
}

#[test]
fn a_resampled_stream_keeps_the_panels_own_buffer_as_the_native_size() {
    let native = size(1_080, 2_400);
    let video = ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 1_600.0 / 1.75, 720.0 / 1.75).unwrap(),
        Some(size(1_600, 720)),
        1.75,
        None,
        None,
        None,
    )
    .unwrap();

    let decorated = single_display::geometry(&video, 1, Some(native)).unwrap();

    let display = decorated.display.unwrap();
    assert_eq!(display.native_pixel_size, native);
    assert_eq!(display.content_rotation, 3);
    // Another panel's buffer (another shape) is left out, not trusted.
    let derived = single_display::geometry(&video, 1, Some(size(1_000, 1_000))).unwrap();
    assert_eq!(derived.display.map(|display| display.native_pixel_size), Some(size(720, 1_600)));
}

#[test]
fn without_a_declared_display_the_native_buffer_is_the_full_pixels_turned_back() {
    let landscape = upright(2_400, 1_080);

    assert_eq!(single_display::native_pixel_size(&landscape, 1), Some(size(1_080, 2_400)));
    assert_eq!(single_display::native_pixel_size(&landscape, 0), Some(size(2_400, 1_080)));
    let declared = single_display::geometry(&landscape, 1, None).unwrap();
    assert_eq!(single_display::native_pixel_size(&declared, 3), Some(size(1_080, 2_400)));
}
