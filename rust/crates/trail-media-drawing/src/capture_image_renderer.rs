//! Draws an image Capture in its device frame: a single-panel device in its 2D shell, held the way
//! it was; a foldable's 3D render placed on the style's background, in its proportion.

use std::f64::consts::PI;

use objc2_core_foundation::{CGPoint, CGRect, CGSize};
use trail_daemon_services::{CaptureImageScene, CaptureShell, CaptureStyle};

use crate::capture_frame_renderer::{CaptureFrameRenderer, MAXIMUM_LONG_SIDE, ScreenSource};
use crate::capture_style::{padding, ratio};
use crate::device_shell_art::DeviceShellArt;
use crate::native::{Bitmap, Color, Picture};
use crate::video_timeline::VideoTimeline;

fn rect(x: f64, y: f64, width: f64, height: f64) -> CGRect {
    CGRect { origin: CGPoint { x, y }, size: CGSize { width, height } }
}

/// A single-panel device in its 2D shell.
pub fn framed_still(scene: &CaptureImageScene, shell: &CaptureShell, style: CaptureStyle) -> Option<Picture> {
    let turns = scene.content_rotation.rem_euclid(4);
    // The renderer draws the panel's native buffer and turns the device the way it was held.
    let native = rotated(&Picture::decode(&scene.screen_png)?, turns)?;
    let size = CGSize { width: native.width() as f64, height: native.height() as f64 };
    let art = DeviceShellArt::render(shell, size)?;
    let held = scene.holding.as_deref().and_then(VideoTimeline::turns).unwrap_or(0);
    let renderer = CaptureFrameRenderer::new(&art, VideoTimeline::still(held, turns), style, 0, &[]);
    renderer.picture(Some(ScreenSource::Image(&native)), 0)
}

/// `device` (transparent around it) centered on the style's background, in its proportion, with its
/// room on each side.
pub fn place(device: &Picture, style: CaptureStyle) -> Option<Picture> {
    let inner = CGSize { width: device.width() as f64, height: device.height() as f64 };
    let room = 1.0 - 2.0 * padding(&style);
    let mut canvas = CGSize { width: inner.width / room, height: inner.height / room };
    let ratio = ratio(&style);
    canvas = if canvas.width / canvas.height < ratio {
        CGSize { width: canvas.height * ratio, height: canvas.height }
    } else {
        CGSize { width: canvas.width, height: canvas.width / ratio }
    };
    let cap = (MAXIMUM_LONG_SIDE / canvas.width.max(canvas.height)).min(1.0);
    let size = CGSize { width: (canvas.width * cap).round(), height: (canvas.height * cap).round() };
    let bitmap = Bitmap::rgba(size.width as usize, size.height as usize)?;
    if let Some(color) = style.background {
        bitmap.set_fill(&Color::srgb(color.red, color.green, color.blue, 1.0));
        bitmap.fill_rect(rect(0.0, 0.0, size.width, size.height));
    }
    bitmap.set_high_quality();
    let drawn = CGSize { width: inner.width * cap, height: inner.height * cap };
    bitmap.draw(
        device,
        rect((size.width - drawn.width) / 2.0, (size.height - drawn.height) / 2.0, drawn.width, drawn.height),
    );
    bitmap.picture()
}

/// `image` turned `turns` quarter turns counterclockwise on screen.
pub fn rotated(image: &Picture, turns: i64) -> Option<Picture> {
    let turns = turns.rem_euclid(4);
    if turns == 0 {
        return Some(image.clone());
    }
    let (width, height) = (image.width() as f64, image.height() as f64);
    let size = if turns % 2 == 1 { CGSize { width: height, height: width } } else { CGSize { width, height } };
    let bitmap = Bitmap::rgba(size.width as usize, size.height as usize)?;
    bitmap.translate(size.width / 2.0, size.height / 2.0);
    bitmap.rotate(turns as f64 * PI / 2.0);
    bitmap.draw(image, rect(-width / 2.0, -height / 2.0, width, height));
    bitmap.picture()
}
