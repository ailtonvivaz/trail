//! What a [`CaptureStyle`] leaves to the drawing.

use trail_daemon_services::{CaptureStyle, DaemonCaptureAspect, DaemonCaptureColor};

/// Room on each side of the device, as a share of the picture's side.
const PADDING: f64 = 0.06;
/// The mirror's gesture color (the system accent).
const TOUCH_COLOR: DaemonCaptureColor = DaemonCaptureColor { red: 0.0, green: 0.48, blue: 1.0 };

/// Width over height; square unless chosen.
pub(crate) fn ratio(style: &CaptureStyle) -> f64 {
    match style.aspect.unwrap_or(DaemonCaptureAspect::Square) {
        DaemonCaptureAspect::Square => 1.0,
        DaemonCaptureAspect::Portrait => 9.0 / 16.0,
        DaemonCaptureAspect::FourByFive => 4.0 / 5.0,
        DaemonCaptureAspect::Landscape => 16.0 / 9.0,
    }
}

pub(crate) fn padding(style: &CaptureStyle) -> f64 {
    style.padding.unwrap_or(PADDING)
}

pub(crate) fn touch_color(style: &CaptureStyle) -> DaemonCaptureColor {
    style.touch_color.unwrap_or(TOUCH_COLOR)
}
