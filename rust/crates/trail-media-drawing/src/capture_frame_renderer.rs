//! Draws one picture of a framed Capture on the GPU: the raw panel inside the shell's opening, the
//! actions over the screen as the mirror shows them, the whole device turned the way it was held,
//! on the chosen background, and what the screen reader said at the bottom. The preview and the
//! export both draw through it.

use std::f64::consts::PI;

use crate::geometry::{CGAffineTransform, CGPoint, CGRect, CGSize};
#[cfg(target_os = "macos")]
use objc2_core_video::CVPixelBuffer;
use trail_daemon_services::CaptureStyle;

use crate::capture_style::{padding, ratio, touch_color};
use crate::device_shell_art::DeviceShellArt;
use crate::native::{Bitmap, Color, Layer, Picture, pooled};
use crate::video_caption::VideoCaption;
use crate::video_caption_strips::VideoCaptionStrips;
use crate::video_timeline::VideoTimeline;

/// Long side cap: a 4K-class file is plenty for a phone, and H.264 stops at 4096.
pub const MAXIMUM_LONG_SIDE: f64 = 2_880.0;
/// The touch layer is drawn at this share of the screen's pixels, then scaled up.
const TOUCH_SCALE: f64 = 0.5;

/// The raw panel as decoded: native buffer layout, upright in its own pixels.
#[derive(Clone, Copy)]
pub enum ScreenSource<'a> {
    Image(&'a Picture),
    /// A decoded 32BGRA picture. Its clean rect is what shows; without one, `visible` (the
    /// segment's width and height) cuts the encoder's padding off the right and the bottom.
    #[cfg(target_os = "macos")]
    Buffer {
        buffer: &'a CVPixelBuffer,
        visible: Option<(f64, f64)>,
    },
}

impl ScreenSource<'_> {
    pub(crate) fn layer(&self) -> Layer {
        match *self {
            Self::Image(picture) => Layer::of(picture),
            #[cfg(target_os = "macos")]
            Self::Buffer { buffer, visible } => Layer::buffer(buffer, visible),
        }
    }
}

/// What is drawn over and around the screen at one instant. While it and the screen stay the same,
/// so does the picture, unless a touch moves on it.
#[derive(Debug, Clone, Copy, PartialEq)]
#[cfg(not(target_os = "macos"))]
pub struct FrameMoment {
    held_angle: f64,
    caption: Option<usize>,
    pub shows_touches: bool,
}

pub struct CaptureFrameRenderer {
    canvas: CGSize,
    size: CGSize,
    /// The screen's opening in device space (pixels, y up).
    display: CGRect,
    under: Layer,
    over: Layer,
    mask: Layer,
    backdrop: Layer,
    timeline: VideoTimeline,
    style: CaptureStyle,
    captions: Option<VideoCaptionStrips>,
    #[cfg(not(target_os = "macos"))]
    stage: std::sync::Mutex<Option<Stage>>,
}

/// What stays the same from one picture to the next while the device is held at `angle`: the
/// processor draws it once, on the canvas.
#[cfg(not(target_os = "macos"))]
#[derive(Clone)]
struct Stage {
    angle: f64,
    placement: CGAffineTransform,
    /// The backdrop with the shell under the screen.
    behind: Layer,
    mask: Option<Layer>,
    over: Option<Layer>,
}

fn rect(x: f64, y: f64, width: f64, height: f64) -> CGRect {
    CGRect { origin: CGPoint { x, y }, size: CGSize { width, height } }
}

fn scaling(x: f64, y: f64) -> CGAffineTransform {
    CGAffineTransform { a: x, b: 0.0, c: 0.0, d: y, tx: 0.0, ty: 0.0 }
}

fn translation(x: f64, y: f64) -> CGAffineTransform {
    CGAffineTransform { a: 1.0, b: 0.0, c: 0.0, d: 1.0, tx: x, ty: y }
}

impl CaptureFrameRenderer {
    /// `captions`: what the screen reader said, drawn over the picture; empty draws none.
    pub fn new(
        art: &DeviceShellArt,
        timeline: VideoTimeline,
        style: CaptureStyle,
        duration_nanoseconds: u64,
        captions: &[VideoCaption],
    ) -> Self {
        let display = rect(
            art.display_rect.origin.x,
            art.size.height - (art.display_rect.origin.y + art.display_rect.size.height),
            art.display_rect.size.width,
            art.display_rect.size.height,
        );
        let canvas = Self::canvas_size(art, &timeline, &style, duration_nanoseconds);
        let bounds = rect(0.0, 0.0, canvas.width, canvas.height);
        pooled(|| {
            let backdrop = match style.background {
                Some(color) => Layer::color(color.red, color.green, color.blue),
                None => Layer::clear(),
            };
            Self {
                canvas,
                size: art.size,
                display,
                under: Layer::of(&art.under),
                over: Layer::of(&art.over),
                mask: Layer::of(&art.mask),
                backdrop: backdrop.cropped(bounds),
                captions: VideoCaptionStrips::new(captions, canvas),
                timeline,
                style,
                #[cfg(not(target_os = "macos"))]
                stage: std::sync::Mutex::default(),
            }
        })
    }

    /// The size of every picture, in pixels.
    pub fn canvas(&self) -> CGSize {
        self.canvas
    }

    /// The captions as drawn, a long one in several parts, for the subtitle track to say the same.
    pub fn caption_parts(&self) -> &[VideoCaption] {
        self.captions.as_ref().map_or(&[], VideoCaptionStrips::captions)
    }

    /// The times (seconds) at which the drawn caption appears, changes or goes.
    pub fn caption_changes(&self) -> Vec<f64> {
        self.captions.as_ref().map(VideoCaptionStrips::changes).unwrap_or_default()
    }

    #[cfg(not(target_os = "macos"))]
    pub fn moment(&self, t: u64) -> FrameMoment {
        FrameMoment {
            held_angle: self.timeline.held_angle(t),
            caption: self.captions.as_ref().and_then(|captions| captions.caption_at(t as f64 / 1e9)),
            shows_touches: self.style.shows_touches && !self.timeline.touch_trails(t).is_empty(),
        }
    }

    /// The device's box in the hold it was in for longest, plus the padding, stretched to the
    /// chosen proportion; capped.
    pub fn canvas_size(art: &DeviceShellArt, timeline: &VideoTimeline, style: &CaptureStyle, duration: u64) -> CGSize {
        let mut sideways = 0u64;
        for (index, hold) in timeline.holds.iter().enumerate().filter(|(_, hold)| hold.turns % 2 == 1) {
            let end = timeline.holds.get(index + 1).map_or(duration, |next| next.t);
            sideways = sideways.saturating_add(end.saturating_sub(hold.t));
        }
        let size = if sideways.saturating_mul(2) > duration {
            CGSize { width: art.size.height, height: art.size.width }
        } else {
            art.size
        };
        let room = 1.0 - 2.0 * padding(style);
        let mut padded = CGSize { width: size.width / room, height: size.height / room };
        let ratio = ratio(style);
        padded = if padded.width / padded.height < ratio {
            CGSize { width: padded.height * ratio, height: padded.height }
        } else {
            CGSize { width: padded.width, height: padded.width / ratio }
        };
        let cap = (MAXIMUM_LONG_SIDE / padded.width.max(padded.height)).min(1.0);
        CGSize { width: (padded.width * cap / 2.0).round() * 2.0, height: (padded.height * cap / 2.0).round() * 2.0 }
    }

    fn bounds(&self) -> CGRect {
        rect(0.0, 0.0, self.canvas.width, self.canvas.height)
    }

    /// The screen in the device's space with the touches over it.
    fn panel(&self, screen: Option<ScreenSource<'_>>, t: u64) -> (Layer, Option<Layer>) {
        let display = self.display;
        let panel = match screen {
            Some(screen) => {
                let screen = screen.layer();
                let extent = screen.extent();
                let (x, y) = (display.size.width / extent.size.width, display.size.height / extent.size.height);
                screen.transformed(scaling(x, y)).transformed(translation(
                    display.origin.x - extent.origin.x * x,
                    display.origin.y - extent.origin.y * y,
                ))
            }
            None => Layer::black().cropped(display),
        };
        let touches = if self.style.shows_touches { self.touch_layer(t) } else { None };
        (panel, touches)
    }

    /// Where the device goes on the canvas, held at `angle` degrees.
    fn placement(&self, angle: f64) -> CGAffineTransform {
        let angle = angle * PI / 180.0;
        let room = 1.0 - 2.0 * padding(&self.style);
        let inner = CGSize { width: self.canvas.width * room, height: self.canvas.height * room };
        let size = self.size;
        let box_width = (size.width * angle.cos()).abs() + (size.height * angle.sin()).abs();
        let box_height = (size.width * angle.sin()).abs() + (size.height * angle.cos()).abs();
        let fit = (inner.width / box_width).min(inner.height / box_height);
        // Turned about its center, then centered on the canvas; clockwise on screen is negative
        // with y up.
        let (sin, cos) = (-angle).sin_cos();
        let (a, b, c, d) = (fit * cos, fit * sin, -fit * sin, fit * cos);
        CGAffineTransform {
            a,
            b,
            c,
            d,
            tx: -size.width / 2.0 * a - size.height / 2.0 * c + self.canvas.width / 2.0,
            ty: -size.width / 2.0 * b - size.height / 2.0 * d + self.canvas.height / 2.0,
        }
    }

    /// The device with its screen at `t`, on the canvas.
    #[cfg(target_os = "macos")]
    fn device(&self, screen: Option<ScreenSource<'_>>, t: u64) -> Layer {
        let (mut panel, touches) = self.panel(screen, t);
        if let Some(touches) = touches {
            panel = touches.over(&panel);
        }
        let masked = panel.masked(&self.mask);
        let device = self.over.over(&masked.over(&self.under));
        device.downsampled(self.placement(self.timeline.held_angle(t))).over(&self.backdrop)
    }

    /// The device with its screen at `t`, on the canvas. Each part is taken to the canvas before
    /// they meet, so a picture costs what changed on it and not the whole device again.
    #[cfg(not(target_os = "macos"))]
    fn device(&self, screen: Option<ScreenSource<'_>>, t: u64) -> Layer {
        let stage = self.stage(self.timeline.held_angle(t));
        let (panel, touches) = self.panel(screen, t);
        let mut panel = panel.downsampled(stage.placement);
        if let Some(touches) = touches {
            panel = touches.downsampled(stage.placement).over(&panel);
        }
        let device = match &stage.mask {
            Some(mask) => panel.masked(mask).over(&stage.behind),
            None => stage.behind,
        };
        match &stage.over {
            Some(over) => over.over(&device),
            None => device,
        }
    }

    #[cfg(not(target_os = "macos"))]
    fn stage(&self, angle: f64) -> Stage {
        let mut kept = self.stage.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(stage) = kept.as_ref().filter(|stage| stage.angle == angle) {
            return stage.clone();
        }
        let placement = self.placement(angle);
        let stage = Stage {
            angle,
            placement,
            behind: self.under.downsampled(placement).over(&self.backdrop),
            mask: self.mask.downsampled(placement).flattened(),
            over: self.over.downsampled(placement).flattened(),
        };
        kept.insert(stage).clone()
    }

    /// The picture at `t`, cropped to the canvas.
    fn layer(&self, screen: Option<ScreenSource<'_>>, t: u64) -> Layer {
        let picture = self.device(screen, t).cropped(self.bounds());
        match &self.captions {
            Some(captions) => picture.captioned(captions, t as f64 / 1e9),
            None => picture,
        }
    }

    /// The picture at `t` from the decoded screen; `None` draws the screen black.
    pub fn picture(&self, screen: Option<ScreenSource<'_>>, t: u64) -> Option<Picture> {
        pooled(|| self.layer(screen, t).picture(self.bounds()))
    }

    /// Draws the picture at `t` into a 32BGRA buffer of the canvas's size.
    #[cfg(target_os = "macos")]
    pub fn render_to_buffer(&self, screen: Option<ScreenSource<'_>>, t: u64, output: &CVPixelBuffer) {
        pooled(|| self.layer(screen, t).render(output, self.bounds()));
    }

    /// The touches under way at `t`, over the screen. `None` when none shows.
    fn touch_layer(&self, t: u64) -> Option<Layer> {
        let touches = self.timeline.touch_trails(t);
        if touches.is_empty() {
            return None;
        }
        let display = self.display;
        let width = (display.size.width * TOUCH_SCALE).round();
        let height = (display.size.height * TOUCH_SCALE).round();
        if !(width > 0.0 && height > 0.0) {
            return None;
        }
        let bitmap = Bitmap::bgra(width as usize, height as usize)?;
        // The panel's native layout, y down, in the layer's pixels.
        bitmap.concat(translation(0.0, height));
        bitmap.concat(scaling(1.0, -1.0));
        let accent = touch_color(&self.style);
        let color = Color::srgb(accent.red, accent.green, accent.blue, 1.0);
        for touch in &touches {
            touch.draw(&bitmap, width, height, &color);
        }
        let image = bitmap.picture()?;
        Some(
            Layer::of(&image)
                .transformed(scaling(display.size.width / width, display.size.height / height))
                .transformed(translation(display.origin.x, display.origin.y)),
        )
    }
}
