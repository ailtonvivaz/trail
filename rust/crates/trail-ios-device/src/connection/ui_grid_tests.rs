//! The interface's point grid of a physical iPad with Display Zoom.

use trail_ios_device_accessibility::IosDeviceAxFrame;
use trail_runtime::{DevicePhysicalOrientation, ScreenGeometry, ScreenPixelSize, ScreenRect};

use super::accessibility_tree::reconciled_tree_geometry;
use super::geometry::IosDeviceUiGrid;

fn geometry(width: f64, height: f64, held: DevicePhysicalOrientation) -> ScreenGeometry {
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, width, height).unwrap(),
        Some(ScreenPixelSize::new(width as i64 * 2, height as i64 * 2).unwrap()),
        2.0,
        Some(held),
        None,
        None,
    )
    .unwrap()
}

fn root(width: f64, height: f64) -> Option<IosDeviceAxFrame> {
    Some(IosDeviceAxFrame { x: 0.0, y: 0.0, width, height })
}

#[test]
fn a_zoomed_tree_root_gives_the_grid_kept_while_the_device_is_held_the_same_way() {
    let lockdown = geometry(1194.0, 834.0, DevicePhysicalOrientation::LandscapeLeft);
    let reconciled = reconciled_tree_geometry(lockdown, root(1389.0, 970.0));
    assert_eq!(reconciled.viewport_in_screen_points, ScreenRect::new(0.0, 0.0, 1389.0, 970.0).unwrap());

    let grid = IosDeviceUiGrid {
        lockdown_viewport: lockdown.viewport_in_screen_points,
        held: lockdown.device_physical_orientation,
        viewport: reconciled.viewport_in_screen_points,
    };
    assert_eq!(grid.viewport_for(&lockdown), Some(reconciled.viewport_in_screen_points));

    let turned = geometry(834.0, 1194.0, DevicePhysicalOrientation::Portrait);
    assert_eq!(grid.viewport_for(&turned), None);
}

#[test]
fn a_root_the_size_of_the_lockdown_viewport_keeps_its_geometry() {
    let lockdown = geometry(1194.0, 834.0, DevicePhysicalOrientation::LandscapeLeft);
    assert_eq!(reconciled_tree_geometry(lockdown, root(1194.0, 834.0)), lockdown);
}
