//! A framed video's pictures drawn one over the other. What stays the same while the device is held
//! one way is drawn once; then each picture costs only its screen.

use std::ops::Range;

use tiny_skia::{Pixmap, PremultipliedColorU8};

use super::layer::Layer;
use super::picture::Picture;
use super::upright::{Placed, lay, on_whole_pixels};
use crate::geometry::{CGAffineTransform, CGPoint, CGRect, CGSize};
use crate::video_caption_strips::CaptionStrip;

/// Pixels of a picture, from its top left corner.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PixelArea {
    pub columns: Range<usize>,
    pub rows: Range<usize>,
}

/// The device's parts in its own space, and what is behind it on the canvas.
pub(crate) struct Shell<'a> {
    pub under: &'a Layer,
    pub mask: &'a Layer,
    pub over: &'a Layer,
    pub backdrop: &'a Layer,
}

/// Pixels of a row one after the other where the screen shows: alone, or each with its own `Mix`.
struct Run {
    row: usize,
    columns: Range<usize>,
    alone: bool,
}

/// What else is in a pixel of the screen.
struct Mix {
    /// How much of it is the screen's.
    share: u8,
    behind: [u8; 4],
    over: [u8; 4],
}

/// The device held one way.
struct Stage {
    /// The device's space to the canvas's.
    placement: CGAffineTransform,
    /// The canvas without a screen.
    still: Pixmap,
    /// Around every run.
    opening: PixelArea,
    runs: Vec<Run>,
    /// The pixels of the runs that are not alone, in their order.
    mixes: Vec<Mix>,
}

/// The canvas of a video, with its last picture.
pub struct FrameCanvas {
    pixels: Pixmap,
    stage: Option<Stage>,
    /// The memory of a screen that is drawn over the opening instead of copied to it.
    screen: Option<Pixmap>,
    /// Where the last picture's caption is.
    caption: Option<PixelArea>,
}

fn channels(pixel: PremultipliedColorU8) -> [u8; 4] {
    [pixel.red(), pixel.green(), pixel.blue(), pixel.alpha()]
}

fn part(value: u8, share: u8) -> u8 {
    ((u32::from(value) * u32::from(share) + 127) / 255) as u8
}

impl Mix {
    fn with(&self, screen: [u8; 4]) -> [u8; 4] {
        let hidden = 255 - part(screen[3], self.share);
        std::array::from_fn(|channel| {
            let device = part(screen[channel], self.share).saturating_add(part(self.behind[channel], hidden));
            self.over[channel].saturating_add(part(device, 255 - self.over[3]))
        })
    }
}

impl Stage {
    fn new(shell: &Shell<'_>, placement: CGAffineTransform, bounds: CGRect) -> Option<Self> {
        let mut behind = shell.backdrop.drawn(bounds)?;
        shell.under.transformed(placement).draw(&mut behind, bounds);
        let mask = shell.mask.transformed(placement).drawn(bounds)?;
        let over = shell.over.transformed(placement).drawn(bounds)?;
        let mut still = behind.clone();
        lay(&mut still, &over);

        let (mut runs, mut mixes): (Vec<Run>, Vec<Mix>) = (Vec::new(), Vec::new());
        let width = still.width() as usize;
        let pixels = mask.pixels().iter().zip(over.pixels()).zip(behind.pixels());
        for (index, ((mask, over), behind)) in pixels.enumerate() {
            let share = mask.red();
            if share == 0 || over.alpha() == 255 {
                continue;
            }
            let alone = share == 255 && over.alpha() == 0;
            if !alone {
                mixes.push(Mix { share, behind: channels(*behind), over: channels(*over) });
            }
            let (row, column) = (index / width, index % width);
            match runs.last_mut() {
                Some(run) if run.row == row && run.columns.end == column && run.alone == alone => run.columns.end += 1,
                _ => runs.push(Run { row, columns: column..column + 1, alone }),
            }
        }
        let opening = PixelArea {
            columns: runs.iter().map(|run| run.columns.start).min().unwrap_or(0)
                ..runs.iter().map(|run| run.columns.end).max().unwrap_or(0),
            rows: runs.first().map_or(0, |run| run.row)..runs.last().map_or(0, |run| run.row + 1),
        };
        Some(Self { placement, still, opening, runs, mixes })
    }
}

impl FrameCanvas {
    pub(crate) fn new(size: CGSize) -> Option<Self> {
        let pixels = Pixmap::new(size.width as u32, size.height as u32)?;
        Some(Self { pixels, stage: None, screen: None, caption: None })
    }

    /// The last picture: RGBA, rows top-down and back to back. Over black, premultiplied colors are
    /// the colors as they are.
    pub fn pixels(&self) -> &[u8] {
        self.pixels.data()
    }

    pub fn size(&self) -> (usize, usize) {
        (self.pixels.width() as usize, self.pixels.height() as usize)
    }

    pub(crate) fn into_picture(self) -> Picture {
        Picture::from_pixmap(self.pixels)
    }

    fn bounds(&self) -> CGRect {
        let size = CGSize { width: f64::from(self.pixels.width()), height: f64::from(self.pixels.height()) };
        CGRect { origin: CGPoint { x: 0.0, y: 0.0 }, size }
    }

    /// Draws a picture over the last one: `screen` and the `touches` over it, in the device's
    /// space, which `placement` takes to the canvas's. Returns where the canvas changed; `None` when
    /// it could not be drawn.
    pub(crate) fn draw(
        &mut self,
        shell: &Shell<'_>,
        placement: CGAffineTransform,
        screen: &Layer,
        touches: Option<&Layer>,
        caption: Option<&CaptionStrip>,
    ) -> Option<Vec<PixelArea>> {
        let bounds = self.bounds();
        let (width, height) = self.size();
        let said = self.caption.take();
        let mut changed;
        let stage = match self.stage.take() {
            Some(stage) if stage.placement == placement => {
                changed = vec![stage.opening.clone()];
                if let Some(area) = said {
                    restore(&mut self.pixels, &stage.still, &area);
                    changed.push(area);
                }
                stage
            }
            _ => {
                let stage = Stage::new(shell, placement, bounds)?;
                self.pixels.data_mut().copy_from_slice(stage.still.data());
                self.screen = None;
                changed = vec![PixelArea { columns: 0..width, rows: 0..height }];
                stage
            }
        };
        self.show(&stage, screen, touches);
        if let Some(strip) = caption {
            let CGPoint { x, y } = strip.frame.origin;
            let place = CGAffineTransform { a: 1.0, b: 0.0, c: 0.0, d: 1.0, tx: x, ty: y };
            let layer = Layer::of(&strip.image).transformed(place);
            layer.draw(&mut self.pixels, bounds);
            let area = layer.covered(width, height);
            if !changed.contains(&area) {
                changed.push(area.clone());
            }
            self.caption = Some(area);
        }
        self.stage = Some(stage);
        Some(changed)
    }

    fn show(&mut self, stage: &Stage, screen: &Layer, touches: Option<&Layer>) {
        let PixelArea { columns, rows } = stage.opening.clone();
        if columns.is_empty() {
            return;
        }
        let screen = screen.transformed(stage.placement);
        let whole = screen.placed_on(self.bounds()).and_then(|(pixels, placement)| on_whole_pixels(pixels, placement));
        if let (Some(whole), None) = (&whole, touches) {
            put(&mut self.pixels, stage, whole);
            return;
        }
        let kept = self.screen.take().or_else(|| Pixmap::new(columns.len() as u32, rows.len() as u32));
        let Some(mut pixels) = kept else { return };
        // The opening in the canvas's space, y up.
        let opening = CGRect {
            origin: CGPoint { x: columns.start as f64, y: f64::from(self.pixels.height()) - rows.end as f64 },
            size: CGSize { width: columns.len() as f64, height: rows.len() as f64 },
        };
        match &whole {
            Some(whole) => {
                for (row, to) in rows.clone().zip(pixels.data_mut().chunks_exact_mut(columns.len() * 4)) {
                    whole.copy_row(row, columns.start, to);
                }
            }
            None => {
                pixels.fill(tiny_skia::Color::TRANSPARENT);
                screen.draw(&mut pixels, opening);
            }
        }
        if let Some(touches) = touches.and_then(Layer::trimmed) {
            touches.transformed(stage.placement).draw(&mut pixels, opening);
        }
        put(&mut self.pixels, stage, &Placed::at(&pixels, columns.start as i64, rows.start as i64));
        self.screen = Some(pixels);
    }
}

/// Brings `area` of `pixels` back to `still`.
fn restore(pixels: &mut Pixmap, still: &Pixmap, area: &PixelArea) {
    let stride = pixels.width() as usize * 4;
    let (left, right) = (area.columns.start * 4, area.columns.end * 4);
    let rows = pixels.data_mut().chunks_exact_mut(stride).zip(still.data().chunks_exact(stride));
    for (to, from) in rows.take(area.rows.end).skip(area.rows.start) {
        to[left..right].copy_from_slice(&from[left..right]);
    }
}

/// Puts `screen` on `pixels`, through the opening of `stage`.
fn put(pixels: &mut Pixmap, stage: &Stage, screen: &Placed<'_>) {
    let stride = pixels.width() as usize * 4;
    let opaque = screen.is_opaque();
    let still = stage.still.data();
    let mut mixes = stage.mixes.iter();
    let mut line = vec![0; stride];
    for run in &stage.runs {
        let (left, right) = (run.columns.start * 4, run.columns.end * 4);
        let to = &mut pixels.data_mut()[run.row * stride..][left..right];
        if run.alone && opaque {
            screen.copy_row(run.row, run.columns.start, to);
            continue;
        }
        let line = &mut line[..right - left];
        screen.copy_row(run.row, run.columns.start, line);
        let behind = &still[run.row * stride..][left..right];
        for ((to, screen), behind) in to.chunks_exact_mut(4).zip(line.chunks_exact(4)).zip(behind.chunks_exact(4)) {
            let screen = [screen[0], screen[1], screen[2], screen[3]];
            let mix = if run.alone { None } else { mixes.next() };
            to.copy_from_slice(&match mix {
                Some(mix) => mix.with(screen),
                None => {
                    Mix { share: 255, behind: [behind[0], behind[1], behind[2], behind[3]], over: [0; 4] }.with(screen)
                }
            });
        }
    }
}
