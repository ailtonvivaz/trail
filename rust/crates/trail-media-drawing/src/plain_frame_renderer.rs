//! The raw screen at its own size with the captions over it: the picture of a video that leaves
//! without a frame.

use crate::geometry::{CGAffineTransform, CGPoint, CGRect, CGSize};
#[cfg(target_os = "macos")]
use objc2_core_video::CVPixelBuffer;

use crate::capture_frame_renderer::ScreenSource;
use crate::native::{Layer, Picture, pooled};
use crate::video_caption_strips::VideoCaptionStrips;

pub struct PlainFrameRenderer {
    captions: VideoCaptionStrips,
}

impl PlainFrameRenderer {
    /// Draws at `captions.canvas()`.
    pub fn new(captions: VideoCaptionStrips) -> Self {
        Self { captions }
    }

    pub fn canvas(&self) -> CGSize {
        self.captions.canvas()
    }

    pub fn captions(&self) -> &VideoCaptionStrips {
        &self.captions
    }

    fn bounds(&self) -> CGRect {
        CGRect { origin: CGPoint { x: 0.0, y: 0.0 }, size: self.canvas() }
    }

    fn layer(&self, screen: Option<ScreenSource<'_>>, t: u64) -> Layer {
        let bounds = self.bounds();
        let black = Layer::black().cropped(bounds);
        let picture = match screen {
            Some(screen) => fitted(screen.layer(), self.canvas()).over(&black).cropped(bounds),
            None => black,
        };
        picture.captioned(&self.captions, t as f64 / 1e9)
    }

    /// The picture at `t` (nanoseconds) from the decoded screen.
    pub fn picture(&self, screen: Option<ScreenSource<'_>>, t: u64) -> Option<Picture> {
        pooled(|| self.layer(screen, t).picture(self.bounds()))
    }

    /// Draws the picture at `t` into a 32BGRA buffer of the canvas's size.
    #[cfg(target_os = "macos")]
    pub fn render_to_buffer(&self, screen: Option<ScreenSource<'_>>, t: u64, output: &CVPixelBuffer) {
        pooled(|| self.layer(screen, t).render(output, self.bounds()));
    }
}

/// `screen` whole and centered in `canvas`: a stretch recorded in the other orientation has another
/// size and is letterboxed, as the export does.
fn fitted(screen: Layer, canvas: CGSize) -> Layer {
    let extent = screen.extent();
    let (width, height) = (extent.size.width, extent.size.height);
    if !(width > 0.0 && height > 0.0) {
        return screen;
    }
    let scale = (canvas.width / width).min(canvas.height / height);
    screen
        .transformed(CGAffineTransform { a: 1.0, b: 0.0, c: 0.0, d: 1.0, tx: -extent.origin.x, ty: -extent.origin.y })
        .transformed(CGAffineTransform { a: scale, b: 0.0, c: 0.0, d: scale, tx: 0.0, ty: 0.0 })
        .transformed(CGAffineTransform {
            a: 1.0,
            b: 0.0,
            c: 0.0,
            d: 1.0,
            tx: (canvas.width - width * scale) / 2.0,
            ty: (canvas.height - height * scale) / 2.0,
        })
}
