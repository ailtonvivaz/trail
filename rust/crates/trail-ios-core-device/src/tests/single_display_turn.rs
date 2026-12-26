//! Single display turn (host witness).

use trail_runtime::{DevicePhysicalOrientation, ScreenDisplay, ScreenGeometry, ScreenPixelSize, ScreenRect};

use crate::IosSingleDisplayTurn;

fn portrait() -> ScreenGeometry {
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 402.0, 874.0).unwrap(),
        Some(ScreenPixelSize::new(1206, 2622).unwrap()),
        3.0,
        None,
        None,
        None,
    )
    .unwrap()
}

#[test]
fn the_host_seed_turns_to_the_reported_interface_rotation() {
    let mut turn = IosSingleDisplayTurn::default();
    turn.reported(1, Some(1));
    let geometry = turn.applied(portrait()).unwrap();
    assert_eq!(geometry.pixel_size, Some(ScreenPixelSize::new(2622, 1206).unwrap()));
    let display = geometry.display.unwrap();
    assert_eq!(display.content_rotation, 1);
    assert_eq!(display.native_pixel_size, ScreenPixelSize::new(1206, 2622).unwrap());
    assert_eq!(geometry.device_physical_orientation, Some(DevicePhysicalOrientation::LandscapeRight));
}

#[test]
fn a_turn_the_interface_refuses_stays_held() {
    let mut turn = IosSingleDisplayTurn::default();
    turn.reported(0, Some(1));
    turn.held = Some(DevicePhysicalOrientation::PortraitUpsideDown);
    let geometry = turn.applied(portrait()).unwrap();
    assert_eq!(geometry.display.unwrap().content_rotation, 0);
    assert_eq!(geometry.device_physical_orientation, Some(DevicePhysicalOrientation::PortraitUpsideDown));
}

#[test]
fn a_turn_made_elsewhere_drops_the_held_orientation() {
    let mut turn = IosSingleDisplayTurn::default();
    turn.reported(0, Some(1));
    turn.held = Some(DevicePhysicalOrientation::LandscapeRight);
    turn.reported(1, Some(1));
    assert_eq!(turn.physical_orientation(), Some(DevicePhysicalOrientation::LandscapeRight));
    turn.held = Some(DevicePhysicalOrientation::PortraitUpsideDown);
    turn.reported(3, Some(1));
    assert_eq!(turn.held, None);
    assert_eq!(turn.physical_orientation(), Some(DevicePhysicalOrientation::LandscapeLeft));
}

#[test]
fn the_guest_reading_outranks_the_host_witness() {
    let mut turn = IosSingleDisplayTurn::default();
    turn.reported(1, Some(1));
    turn.held = Some(DevicePhysicalOrientation::LandscapeRight);
    let runner = ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 874.0, 402.0).unwrap(),
        Some(ScreenPixelSize::new(2622, 1206).unwrap()),
        3.0,
        Some(DevicePhysicalOrientation::PortraitUpsideDown),
        Some(ScreenDisplay::new(1, 1, None, ScreenPixelSize::new(1206, 2622).unwrap(), 1).unwrap()),
        None,
    )
    .unwrap();
    assert_eq!(turn.applied(runner).unwrap(), runner);
}
