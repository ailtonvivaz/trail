//! The pure rules for turning an element's activation point into a tap point.

use trail_runtime::{NormalizedPoint, ScreenGeometry, ScreenPoint, ScreenRect};

pub struct IosAccessibilityActivation;

impl IosAccessibilityActivation {
    /// The point to tap, normalized to the viewport, or `None` when there is no honest one.
    pub fn normalized_point(
        activation: Option<ScreenPoint>,
        frame: Option<ScreenRect>,
        geometry: &ScreenGeometry,
    ) -> Option<NormalizedPoint> {
        let mut activation = activation?;
        let viewport = geometry.viewport_in_screen_points;
        if !(viewport.width > 0.0 && viewport.height > 0.0) {
            return None;
        }
        // A text field being edited also reports (0, 0), with its frame on screen (measured on
        // UIKit and React Native fields). That point is the screen corner, not the field: its frame
        // stands in, at the centre, unless the frame itself holds the corner.
        if activation.x == 0.0
            && activation.y == 0.0
            && let Some(frame) = frame
            && frame.width > 0.0
            && frame.height > 0.0
            && (frame.x > 0.0 || frame.y > 0.0)
            && let Ok(centre) = ScreenPoint::new(frame.x + frame.width / 2.0, frame.y + frame.height / 2.0)
        {
            activation = centre;
        }
        // An element scrolled out of view reports an activation point of (0, 0): inside the
        // viewport, and the top-left corner of the screen. Measured in Settings on a row with frame
        // y 1084 in an 874-tall viewport. Its frame is the honest witness: an element whose frame
        // does not meet the viewport is not on screen, whatever point it claims.
        if let Some(frame) = frame {
            let meets_viewport = frame.x < viewport.x + viewport.width
                && frame.x + frame.width > viewport.x
                && frame.y < viewport.y + viewport.height
                && frame.y + frame.height > viewport.y;
            if !meets_viewport {
                return None;
            }
        }
        let x = (activation.x - viewport.x) / viewport.width;
        let y = (activation.y - viewport.y) / viewport.height;
        NormalizedPoint::new(x, y).ok()
    }

    /// Where an activation point falls relative to the viewport, normalized, for a refusal that
    /// says where the element is. `None` when there is no activation point at all.
    pub fn normalized_position(activation: Option<ScreenPoint>, geometry: &ScreenGeometry) -> Option<(f64, f64)> {
        let activation = activation?;
        let viewport = geometry.viewport_in_screen_points;
        (viewport.width > 0.0 && viewport.height > 0.0)
            .then(|| ((activation.x - viewport.x) / viewport.width, (activation.y - viewport.y) / viewport.height))
    }
}
