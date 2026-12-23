//! What the screen reader said, drawn on a video's picture: one caption at a time, white on a dark
//! strip centered at the bottom, as a film's subtitles. Every export and preview draws through it,
//! so the strip looks the same everywhere.
//!
//! Sizes follow the canvas, so a phone's screen and a framed 4K canvas read alike. A caption takes
//! at most [`MAXIMUM_CAPTION_LINES`] lines; what does not fit is said in several captions in a row,
//! never cut or drawn smaller. Each one is laid out once and kept.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError};

use crate::geometry::{CGPoint, CGRect, CGSize};
#[cfg(target_os = "macos")]
use objc2_core_video::CVPixelBuffer;

#[cfg(target_os = "macos")]
use crate::LOG;
use crate::native::{Bitmap, Color, Font, Line, Picture, Typesetter};
#[cfg(target_os = "macos")]
use crate::native::with_bgra_bitmap;
use crate::video_caption::VideoCaption;
use crate::video_caption_parts;

pub const MAXIMUM_CAPTION_LINES: usize = 2;
/// The text's size, as a share of the canvas's short side.
pub(crate) const TEXT_SHARE: f64 = 0.04;
/// The strip's widest, as a share of the canvas's width.
pub(crate) const WIDTH_SHARE: f64 = 0.85;
/// The gap under the strip, as a share of the canvas's height.
pub(crate) const BOTTOM_SHARE: f64 = 0.04;
pub(crate) const MINIMUM_TEXT_SIZE: f64 = 12.0;

/// One caption drawn: its picture and where it goes on the canvas (pixels, y up).
#[derive(Clone)]
pub struct CaptionStrip {
    pub image: Picture,
    pub frame: CGRect,
}

pub struct VideoCaptionStrips {
    captions: Vec<VideoCaption>,
    canvas: CGSize,
    strips: Mutex<HashMap<usize, Option<Arc<CaptionStrip>>>>,
}

impl VideoCaptionStrips {
    /// `None` when there is nothing to draw.
    pub fn new(captions: &[VideoCaption], canvas: CGSize) -> Option<Self> {
        let mut shown: Vec<&VideoCaption> =
            captions.iter().filter(|caption| caption.end > caption.start && !caption.text.trim().is_empty()).collect();
        shown.sort_by(|a, b| a.start.total_cmp(&b.start));
        if shown.is_empty() || !(canvas.width >= 1.0 && canvas.height >= 1.0) {
            return None;
        }
        let layout = Layout::new(canvas);
        Some(Self {
            captions: shown.into_iter().flat_map(|caption| video_caption_parts::parts(caption, &layout)).collect(),
            canvas,
            strips: Mutex::new(HashMap::new()),
        })
    }

    /// The captions as drawn, in order: a long one is several. The subtitle track carries the same.
    pub fn captions(&self) -> &[VideoCaption] {
        &self.captions
    }

    pub fn canvas(&self) -> CGSize {
        self.canvas
    }

    /// The caption said at `seconds` of the video, if any.
    pub fn caption_at(&self, seconds: f64) -> Option<usize> {
        self.captions.iter().rposition(|caption| caption.start <= seconds && seconds < caption.end)
    }

    /// The times (seconds) at which the drawn caption appears, changes or goes, in order. An export
    /// that writes a picture only when the screen changed writes one at each, too.
    pub fn changes(&self) -> Vec<f64> {
        let mut times: Vec<f64> = self.captions.iter().flat_map(|caption| [caption.start, caption.end]).collect();
        times.sort_by(f64::total_cmp);
        times.dedup();
        times
    }

    /// The strip drawn at `seconds`; `None` while nothing is said.
    pub fn strip(&self, seconds: f64) -> Option<Arc<CaptionStrip>> {
        let index = self.caption_at(seconds)?;
        let mut strips = self.strips.lock().unwrap_or_else(PoisonError::into_inner);
        strips.entry(index).or_insert_with(|| strip(&self.captions[index].text, self.canvas).map(Arc::new)).clone()
    }

    /// Draws the caption said at `seconds` into `bitmap`, which covers the canvas with y up.
    pub fn draw(&self, seconds: f64, bitmap: &Bitmap) {
        if let Some(strip) = self.strip(seconds) {
            bitmap.draw(&strip.image, strip.frame);
        }
    }

    /// Draws the caption said at `seconds` on a 32BGRA picture of the canvas's size, in place.
    #[cfg(target_os = "macos")]
    pub fn draw_on_buffer(&self, seconds: f64, buffer: &CVPixelBuffer) {
        let Some(strip) = self.strip(seconds) else { return };
        if with_bgra_bitmap(buffer, |bitmap| bitmap.draw(&strip.image, strip.frame)).is_none() {
            LOG.debug("Video caption not drawn: the picture is not 32BGRA", &[]);
        }
    }
}

/// The text's size and room on a canvas, shared by drawing and by splitting a long caption.
pub(crate) struct Layout {
    size: f64,
    font: Font,
    horizontal: f64,
    vertical: f64,
    /// The widest line.
    pub(crate) width: f64,
}

impl Layout {
    pub(crate) fn new(canvas: CGSize) -> Self {
        let size = (canvas.width.min(canvas.height) * TEXT_SHARE).max(MINIMUM_TEXT_SIZE);
        let horizontal = (size * 0.6).round();
        Self {
            size,
            font: Font::semibold_system(size),
            horizontal,
            vertical: (size * 0.35).round(),
            width: canvas.width * WIDTH_SHARE - 2.0 * horizontal,
        }
    }

    /// False on a canvas too narrow for text: nothing is drawn there.
    pub(crate) fn has_room(&self) -> bool {
        self.width > self.size
    }

    /// White text in the strip's font.
    pub(crate) fn typesetter(&self, text: &str) -> Option<Typesetter> {
        Typesetter::new(text, &self.font, &Color::gray(1.0, 1.0))
    }

    /// The text broken into lines of `width`.
    pub(crate) fn lines(&self, text: &str) -> Vec<Line> {
        let Some(typesetter) = self.typesetter(text) else { return Vec::new() };
        let length = text.encode_utf16().count();
        let mut lines = Vec::new();
        let mut start = 0;
        while start < length {
            let count = typesetter.line_length(start, self.width);
            if count == 0 {
                break;
            }
            let Some(line) = typesetter.line(start, count) else { break };
            lines.push(line);
            start += count;
        }
        lines
    }
}

pub(crate) fn strip(text: &str, canvas: CGSize) -> Option<CaptionStrip> {
    let layout = Layout::new(canvas);
    if !layout.has_room() {
        return None;
    }
    let lines = layout.lines(text.trim());
    if lines.is_empty() {
        return None;
    }
    let (ascent, descent, leading) = layout.font.metrics();
    let line_height = (ascent + descent + leading).ceil();
    let widths: Vec<f64> =
        lines.iter().map(|line| layout.width.min(line.width() - line.trailing_whitespace_width())).collect();
    let widest = widths.iter().copied().fold(0.0, f64::max);
    let width = (widest + 2.0 * layout.horizontal).ceil();
    let height = (lines.len() as f64 * line_height + 2.0 * layout.vertical).ceil();
    let bitmap = Bitmap::bgra(width as usize, height as usize)?;
    let bounds = CGRect { origin: CGPoint { x: 0.0, y: 0.0 }, size: CGSize { width, height } };
    bitmap.set_fill(&Color::gray(0.0, 0.75));
    bitmap.fill_rounded_rect(bounds, layout.size * 0.4);
    for (index, (line, line_width)) in lines.iter().zip(&widths).enumerate() {
        let baseline = height - layout.vertical - ascent - index as f64 * line_height;
        bitmap.draw_line(line, ((width - line_width) / 2.0).round(), baseline.round());
    }
    let frame = CGRect {
        origin: CGPoint { x: ((canvas.width - width) / 2.0).round(), y: (canvas.height * BOTTOM_SHARE).round() },
        size: bounds.size,
    };
    Some(CaptionStrip { image: bitmap.picture()?, frame })
}
