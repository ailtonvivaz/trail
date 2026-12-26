//! Values several output tests build the same way.

use trail_runtime::{
    InputAction, InputActionRequest, InputCompletionPolicy, NormalizedPoint, PhysicalInputAction, ScreenGeometry,
    ScreenPixelSize, ScreenRect,
};

/// A PNG signature and `IHDR` header declaring `width` by `height` pixels.
pub fn png_header(width: u32, height: u32) -> Vec<u8> {
    let mut bytes = vec![137, 80, 78, 71, 13, 10, 26, 10];
    bytes.extend([0, 0, 0, 13]);
    bytes.extend(*b"IHDR");
    bytes.extend(width.to_be_bytes());
    bytes.extend(height.to_be_bytes());
    bytes
}

pub fn rect(x: f64, y: f64, width: f64, height: f64) -> ScreenRect {
    ScreenRect::new(x, y, width, height).unwrap()
}

/// A 100x200 point screen at scale 2.
pub fn geometry() -> ScreenGeometry {
    let pixels = ScreenPixelSize::new(200, 400).unwrap();
    ScreenGeometry::new(rect(0.0, 0.0, 100.0, 200.0), Some(pixels), 2.0, None, None, None).unwrap()
}

pub fn point(x: f64, y: f64) -> NormalizedPoint {
    NormalizedPoint::new(x, y).unwrap()
}

pub fn request(
    action_id: impl Into<String>,
    action: InputAction,
    completion: InputCompletionPolicy,
) -> InputActionRequest {
    InputActionRequest::new(action_id, action, completion, false, None, false).unwrap()
}

/// A tap in the middle of the screen that only waits for its dispatch.
pub fn center_tap(action_id: impl Into<String>) -> InputActionRequest {
    let action = InputAction::Physical(PhysicalInputAction::Tap { point: point(0.5, 0.5) });
    request(action_id, action, InputCompletionPolicy::dispatch())
}
