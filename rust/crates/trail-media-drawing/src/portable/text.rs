//! The fonts, line breaking and line drawing the captions and the badge need, with the computer's
//! own sans serif font. Positions are UTF-16 units, as on the Mac.

use std::sync::{Mutex, OnceLock, PoisonError};

use cosmic_text::fontdb::{Database, Query};
use cosmic_text::{Attrs, Buffer, Family, FontSystem, Metrics, Shaping, Style, SwashCache, Weight, Wrap};
use tiny_skia::{Pixmap, PremultipliedColorU8};
use trail_logging::LogValue;

use super::bitmap::Color;
use crate::LOG;
use crate::geometry::CGPoint;

struct Engine {
    fonts: FontSystem,
    glyphs: SwashCache,
    /// The weights the family is installed in.
    weights: Vec<u16>,
}

impl Engine {
    /// The family's weight nearest to `wanted`, the heavier of two: one it does not have would send
    /// every word to another family.
    fn weight(&self, wanted: Weight) -> Weight {
        let nearest = self.weights.iter().copied().min_by_key(|&weight| (weight.abs_diff(wanted.0), u16::MAX - weight));
        nearest.map_or(wanted, Weight)
    }
}

/// `None` when the computer has no fonts: nothing is written on the picture then.
fn engine() -> Option<&'static Mutex<Engine>> {
    static ENGINE: OnceLock<Option<Mutex<Engine>>> = OnceLock::new();
    ENGINE
        .get_or_init(|| {
            let mut fonts = FontSystem::new();
            let count = fonts.db().len();
            let family = installed_sans_serif(fonts.db());
            LOG.debug(
                "Fonts read",
                &[("fonts", LogValue::public(count)), ("family", LogValue::private(family.as_deref().unwrap_or("-")))],
            );
            if let Some(family) = family {
                fonts.db_mut().set_sans_serif_family(family);
            }
            let name = fonts.db().family_name(&Family::SansSerif).to_owned();
            let upright = fonts
                .db()
                .faces()
                .filter(|face| face.style == Style::Normal && face.families.iter().any(|(family, _)| *family == name));
            let weights = upright.map(|face| face.weight.0).collect();
            (count > 0).then(|| Mutex::new(Engine { fonts, glyphs: SwashCache::new(), weights }))
        })
        .as_ref()
}

/// The family text is written in. One that is not installed would send every word through all the
/// others in search of its letters.
fn installed_sans_serif(fonts: &Database) -> Option<String> {
    /// What the systems and their desktops write in, the most complete first.
    const KNOWN: [&str; 9] = [
        "Segoe UI",
        "Noto Sans",
        "Open Sans",
        "Ubuntu",
        "Cantarell",
        "DejaVu Sans",
        "Liberation Sans",
        "Roboto",
        "Arial",
    ];
    let has = |family: &str| fonts.query(&Query { families: &[Family::Name(family)], ..Query::default() }).is_some();
    let default = fonts.family_name(&Family::SansSerif).to_owned();
    if has(&default) {
        return Some(default);
    }
    if let Some(known) = KNOWN.into_iter().find(|family| has(family)) {
        return Some(known.to_owned());
    }
    fonts.faces().find_map(|face| face.families.first()).map(|(name, _)| name.clone())
}

pub(crate) struct Font {
    size: f64,
    weight: Weight,
}

impl Font {
    pub(crate) fn emphasized_system(size: f64) -> Self {
        Self { size, weight: Weight::BOLD }
    }

    pub(crate) fn semibold_system(size: f64) -> Self {
        Self { size, weight: Weight::SEMIBOLD }
    }

    /// Ascent, descent and leading.
    pub(crate) fn metrics(&self) -> (f64, f64, f64) {
        let usual = (self.size * 0.95, self.size * 0.25, 0.0);
        let Some(engine) = engine() else { return usual };
        let mut engine = engine.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(shaped) = shaped(&mut engine, "x", self) else { return usual };
        let line = shaped.lines.first().and_then(|line| line.layout_opt()).and_then(|lines| lines.first().cloned());
        let Some(glyph) = line.as_ref().and_then(|line| line.glyphs.first()) else { return usual };
        let Some(font) = engine.fonts.get_font(glyph.font_id) else { return usual };
        let metrics = font.as_swash().metrics(&[]).scale(self.size as f32);
        (f64::from(metrics.ascent), f64::from(metrics.descent.abs()), f64::from(metrics.leading.max(0.0)))
    }
}

/// `text` laid out on one line.
fn shaped(engine: &mut Engine, text: &str, font: &Font) -> Option<Buffer> {
    let size = font.size as f32;
    if size <= 0.0 {
        return None;
    }
    let mut buffer = Buffer::new(&mut engine.fonts, Metrics::new(size, size * 1.25));
    buffer.set_wrap(&mut engine.fonts, Wrap::None);
    buffer.set_size(&mut engine.fonts, None, None);
    let attributes = Attrs::new().family(Family::SansSerif).weight(engine.weight(font.weight));
    buffer.set_text(&mut engine.fonts, text, &attributes, Shaping::Advanced);
    buffer.shape_until_scroll(&mut engine.fonts, false);
    Some(buffer)
}

/// Breaks a text set in one font and color into lines.
pub(crate) struct Typesetter {
    text: String,
    font: Font,
    color: Color,
    /// Where each UTF-16 unit starts in `text`, and its end.
    bytes: Vec<usize>,
    /// The width of the text before each unit.
    before: Vec<f64>,
    /// For each unit, where the text before it ends without its last spaces.
    shown: Vec<usize>,
    /// Where a line may end.
    breaks: Vec<usize>,
    /// Where a line always ends.
    ends: Vec<usize>,
}

impl Typesetter {
    pub(crate) fn new(text: &str, font: &Font, color: &Color) -> Option<Self> {
        let mut engine = engine()?.lock().unwrap_or_else(PoisonError::into_inner);
        let (breaks, ends) = line_breaks(text);
        // A break inside the text is a space to the one line it is measured on.
        let text = text.replace(['\n', '\r', '\u{b}', '\u{c}', '\u{85}', '\u{2028}', '\u{2029}'], " ");
        let mut bytes = Vec::with_capacity(text.len() + 1);
        for (at, character) in text.char_indices() {
            bytes.extend(std::iter::repeat_n(at, character.len_utf16()));
        }
        bytes.push(text.len());
        let mut widths = vec![0.0; text.len() + 1];
        let buffer = shaped(&mut engine, &text, font)?;
        for glyph in buffer.layout_runs().flat_map(|run| run.glyphs) {
            widths[glyph.end] += f64::from(glyph.w);
        }
        let mut total = 0.0;
        for width in &mut widths {
            total += *width;
            *width = total;
        }
        let before = bytes.iter().map(|&at| widths[at]).collect();
        let mut shown = vec![0];
        for character in text.chars() {
            let (last, trimmed) = (shown.len(), shown[shown.len() - 1]);
            for unit in last..last + character.len_utf16() {
                shown.push(if character.is_whitespace() { trimmed } else { unit });
            }
        }
        let font = Font { size: font.size, weight: font.weight };
        Some(Self { text, font, color: *color, bytes, before, shown, breaks, ends })
    }

    fn length(&self) -> usize {
        self.bytes.len() - 1
    }

    /// How many units fit a line of `width` that starts at `start`. Spaces at its end take no room.
    pub(crate) fn line_length(&self, start: usize, width: f64) -> usize {
        if start >= self.length() {
            return 0;
        }
        let fits = |end: usize| self.before[self.shown[end].max(start)] - self.before[start] <= width;
        let last = self.ends[self.ends.partition_point(|&end| end <= start)];
        let next = self.breaks.partition_point(|&end| end <= start);
        let words = self.breaks[next..].iter().take_while(|&&end| end <= last && fits(end)).last();
        if let Some(end) = words {
            return end - start;
        }
        // One word wider than the line is cut between characters, and moves on by at least one.
        let characters = (start + 1..=self.length()).filter(|&end| end == self.length() || self.starts_character(end));
        let mut end = None;
        for candidate in characters {
            if end.is_some() && !fits(candidate) {
                break;
            }
            end = Some(candidate);
        }
        end.unwrap_or(self.length()) - start
    }

    fn starts_character(&self, unit: usize) -> bool {
        self.bytes[unit] != self.bytes[unit - 1]
    }

    pub(crate) fn line(&self, start: usize, count: usize) -> Option<Line> {
        let end = start.checked_add(count).filter(|end| *end <= self.length())?;
        let text = &self.text[self.bytes[start]..self.bytes[end]];
        let mut engine = engine()?.lock().unwrap_or_else(PoisonError::into_inner);
        let buffer = shaped(&mut engine, text, &self.font)?;
        let width_of = |from: usize| {
            buffer
                .layout_runs()
                .flat_map(|run| run.glyphs)
                .filter(|glyph| glyph.start >= from)
                .map(|glyph| f64::from(glyph.w))
                .sum::<f64>()
        };
        let (width, trailing) = (width_of(0), width_of(text.trim_end().len()));
        Some(Line { buffer, color: self.color, width, trailing })
    }
}

pub(crate) struct Line {
    buffer: Buffer,
    color: Color,
    width: f64,
    trailing: f64,
}

impl Line {
    pub(crate) fn width(&self) -> f64 {
        self.width
    }

    pub(crate) fn trailing_whitespace_width(&self) -> f64 {
        self.trailing
    }

    /// Writes the line on `target` with its baseline starting at `start`, in pixels.
    pub(super) fn draw(&self, target: &mut Pixmap, start: CGPoint) {
        let Some(engine) = engine() else { return };
        let mut engine = engine.lock().unwrap_or_else(PoisonError::into_inner);
        let Engine { fonts, glyphs, .. } = &mut *engine;
        let color = self.color.skia().to_color_u8();
        let color = cosmic_text::Color::rgba(color.red(), color.green(), color.blue(), color.alpha());
        for glyph in self.buffer.layout_runs().flat_map(|run| run.glyphs) {
            let glyph = glyph.physical((start.x as f32, start.y as f32), 1.0);
            glyphs.with_pixels(fonts, glyph.cache_key, color, |x, y, ink| {
                blend(target, glyph.x + x, glyph.y + y, ink);
            });
        }
    }
}

fn blend(target: &mut Pixmap, x: i32, y: i32, ink: cosmic_text::Color) {
    let (Ok(x), Ok(y)) = (u32::try_from(x), u32::try_from(y)) else { return };
    if x >= target.width() || y >= target.height() || ink.a() == 0 {
        return;
    }
    let at = (y * target.width() + x) as usize;
    let below = target.pixels()[at];
    let alpha = u32::from(ink.a());
    let over = |ink: u8, below: u8| ((u32::from(ink) * alpha + u32::from(below) * (255 - alpha) + 127) / 255) as u8;
    let opacity = over(255, below.alpha());
    let channel = |ink: u8, below: u8| over(ink, below).min(opacity);
    let pixel = PremultipliedColorU8::from_rgba(
        channel(ink.r(), below.red()),
        channel(ink.g(), below.green()),
        channel(ink.b(), below.blue()),
        opacity,
    );
    if let Some(pixel) = pixel {
        target.pixels_mut()[at] = pixel;
    }
}

/// The end of each stretch that stays on one line, by the Unicode rules (Chinese has no spaces),
/// up to the text's end, in UTF-16 units.
pub(crate) fn line_break_ends(text: &str) -> Vec<usize> {
    line_breaks(text).0
}

/// Where a line may end and where it always does, in UTF-16 units. Both hold the text's end.
fn line_breaks(text: &str) -> (Vec<usize>, Vec<usize>) {
    let (mut allowed, mut always) = (Vec::new(), Vec::new());
    let (mut byte, mut unit) = (0, 0);
    for (at, kind) in unicode_linebreak::linebreaks(text) {
        unit += text[byte..at].encode_utf16().count();
        byte = at;
        allowed.push(unit);
        if kind == unicode_linebreak::BreakOpportunity::Mandatory {
            always.push(unit);
        }
    }
    let length = unit + text[byte..].encode_utf16().count();
    for ends in [&mut allowed, &mut always] {
        if ends.last() != Some(&length) {
            ends.push(length);
        }
    }
    (allowed, always)
}
