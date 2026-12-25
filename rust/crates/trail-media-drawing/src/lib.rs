//! The pictures of a Capture: a still, or one picture of a video, inside the device's frame or bare,
//! on the style's background, with the touches and the screen reader's captions.
//!
//! Stills:
//! - [`framed_still`] draws an image Capture of a single-panel device in its 2D shell.
//! - [`place`] centers an already drawn device (a 3D render) on the style's background.
//! - [`video_badge`] marks a video's card.
//!
//! Videos, one picture per call, with the shell rasterized once:
//! - [`DeviceShellArt::render`] once per export, then [`CaptureFrameRenderer::new`].
//! - [`CaptureFrameRenderer::render_to_buffer`] draws into a 32BGRA pixel buffer of
//!   [`CaptureFrameRenderer::canvas`] size; [`CaptureFrameRenderer::picture`] returns a picture.
//!   Off the Mac, `CaptureFrameRenderer::draw` draws each picture over the last one.
//! - [`PlainFrameRenderer`] does the same for the raw screen with captions.
//! - [`VideoCaptionStrips::changes`] are the times at which the drawn caption changes;
//!   [`CaptureFrameRenderer::caption_parts`] is what a subtitle track says.
//!
//! Every renderer is `Send + Sync`. Times are nanoseconds from the video's start unless a name
//! says seconds. Pictures, bitmaps and layouts are y up. The Mac draws them with its own frameworks
//! (`native`), the other systems on the processor (`portable`); the rules above are the same.

mod capture_frame_renderer;
mod capture_image_renderer;
mod capture_style;
mod daemon_drawing;
mod device_shell_art;
mod geometry;
mod media_vocabulary;
#[cfg_attr(not(target_os = "macos"), path = "portable/mod.rs")]
mod native;
mod plain_frame_renderer;
mod touch_trail;
mod touch_trail_drawing;
mod touch_trail_moment;
mod video_caption;
mod video_caption_parts;
mod video_caption_strips;
mod video_timeline;

#[cfg(test)]
mod tests;

pub use capture_frame_renderer::{CaptureFrameRenderer, MAXIMUM_LONG_SIDE, ScreenSource};
pub use capture_image_renderer::{framed_still, place, rotated};
pub use daemon_drawing::video_badge;
pub use device_shell_art::DeviceShellArt;
pub use geometry::{CGPoint, CGRect, CGSize};
pub use media_vocabulary::{FoldPanel, FoldPoseName, ScreenContentRotation, ScreenVisionEffect};
pub use native::{Bitmap, Color, Picture};
#[cfg(not(target_os = "macos"))]
pub use native::{FrameCanvas, PixelArea};
#[cfg(target_os = "macos")]
pub use objc2_core_foundation::CFRetained;
#[cfg(target_os = "macos")]
pub use objc2_core_graphics::{CGContext, CGImage};
#[cfg(target_os = "macos")]
pub use objc2_core_video::CVPixelBuffer;
pub use plain_frame_renderer::PlainFrameRenderer;
pub use touch_trail::{TouchPathPoint, TouchSample, TouchTrail};
pub use touch_trail_moment::TouchTrailMoment;
pub use video_caption::VideoCaption;
pub use video_caption_strips::{CaptionStrip, MAXIMUM_CAPTION_LINES, VideoCaptionStrips};
pub use video_timeline::{
    VideoTimeline, VideoTimelineAction, VideoTimelineHinge, VideoTimelineHold, VideoTimelineLit, VideoTimelinePoint,
    VideoTimelineUpright, VideoTimelineView, native_point,
};

use trail_logging::{Area, Logger};

static LOG: Logger = Logger::new(Area::Media, "render");
