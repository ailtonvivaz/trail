//! How a device goes Home on the Indigo transport.

use trail_runtime::{DeviceFrameCornerRadii, ScreenGeometry};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IosSystemNavigationStyle {
    EdgeGesture,
    HomeButton,
}

impl IosSystemNavigationStyle {
    pub fn resolve(corner_radii: Option<DeviceFrameCornerRadii>, geometry: &ScreenGeometry) -> Self {
        // A foldable's edge gesture goes through the built-in slot (the last registered panel) in
        // upright points; the Indigo Home button reaches SpringBoard on either panel.
        if geometry.display.is_some_and(|display| display.is_foldable()) {
            return Self::HomeButton;
        }
        let viewport = geometry.viewport_in_screen_points;
        let short_edge = viewport.width.min(viewport.height);
        let long_edge = viewport.width.max(viewport.height);
        if short_edge > 0.0 && long_edge / short_edge >= 1.9 {
            return Self::EdgeGesture;
        }
        let rounded = corner_radii.is_some_and(|radii| {
            [radii.top_left, radii.top_right, radii.bottom_right, radii.bottom_left].iter().any(|radius| *radius > 0.0)
        });
        if rounded { Self::EdgeGesture } else { Self::HomeButton }
    }
}
