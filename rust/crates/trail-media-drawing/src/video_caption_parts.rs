//! Splits a caption that does not fit the strip's lines into captions shown one after the other, so
//! the whole text is read and nothing is cut.
//!
//! - As few parts as fit, broken between words: at a pause in the text when one is near, and with
//!   parts of a similar length, so the last one is not a stray word.
//! - The parts share the caption's time by their number of characters: the reader tells when a
//!   phrase began and ended, not each word. The last ends where the voice did.
//! - A caption cut short is spread over the time its whole text would have taken (`whole_end`) and
//!   ends at the cut: the parts the voice never reached are left out.

use unicode_segmentation::UnicodeSegmentation;

use crate::native::{Typesetter, line_break_ends};
use crate::video_caption::VideoCaption;
use crate::video_caption_strips::{Layout, MAXIMUM_CAPTION_LINES};

/// A part the voice only just reached before the cut would flash; the one before it stays.
const SHORTEST_CUT_PART: f64 = 0.25;

pub(crate) fn parts(caption: &VideoCaption, layout: &Layout) -> Vec<VideoCaption> {
    if !layout.has_room() {
        return vec![caption.clone()];
    }
    let texts = split(&caption.text, layout);
    if texts.len() <= 1 {
        return texts.into_iter().map(|text| VideoCaption::new(text, caption.start, caption.end)).collect();
    }
    let lengths: Vec<usize> = texts.iter().map(|text| text.graphemes(true).count()).collect();
    let total = lengths.iter().sum::<usize>() as f64;
    let whole = caption.end.max(caption.whole_end.unwrap_or(caption.end));
    let mut said = 0;
    let starts: Vec<f64> = lengths
        .iter()
        .map(|length| {
            let start = caption.start + (whole - caption.start) * said as f64 / total;
            said += length;
            start
        })
        .collect();
    let was_cut = whole > caption.end;
    let shortest = if was_cut { SHORTEST_CUT_PART } else { 0.0 };
    let reached: Vec<usize> =
        (0..starts.len()).filter(|&index| index == 0 || starts[index] < caption.end - shortest).collect();
    reached
        .iter()
        .enumerate()
        .map(|(position, &index)| {
            let end = reached.get(position + 1).map_or(caption.end, |&next| starts[next]);
            VideoCaption::new(texts[index].clone(), starts[index], end)
        })
        .collect()
}

fn is_newline(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{b}' | '\u{c}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// `text` in as few pieces as fit [`MAXIMUM_CAPTION_LINES`] lines each, in order, without the
/// spaces between them.
pub(crate) fn split(text: &str, layout: &Layout) -> Vec<String> {
    // A line break inside the text is a pause like any other, not a line of its own.
    let text = text.split(is_newline).map(str::trim).filter(|line| !line.is_empty()).collect::<Vec<_>>().join(" ");
    let units: Vec<u16> = text.encode_utf16().collect();
    let mut measure = LineMeasure { units: &units, layout, base: 0, length: 0, typesetter: None };
    if units.is_empty() || measure.end(0) >= units.len() {
        return vec![text];
    }

    // Where a part may begin: between words, and inside one only when it fills a part by itself.
    let mut breaks = vec![0usize];
    let mut last = 0;
    for end in line_break_ends(&text) {
        loop {
            let reach = measure.end(last);
            if reach >= end {
                break;
            }
            breaks.push(reach);
            last = reach;
        }
        if end > last {
            breaks.push(end);
            last = end;
        }
    }
    // Each break with those a part that starts there may end at: only the few within two lines, so
    // a text of any length is split in time proportional to it.
    let ends: Vec<std::ops::Range<usize>> = (0..breaks.len())
        .map(|from| {
            let furthest = measure.end(breaks[from]);
            let within = breaks[from + 1..].iter().take_while(|&&end| end <= furthest).count();
            from + 1..from + 1 + within
        })
        .collect();
    // The fewest parts that take the text up to each break.
    let mut fewest = vec![usize::MAX; breaks.len()];
    fewest[0] = 0;
    for from in 0..breaks.len() {
        if fewest[from] == usize::MAX {
            continue;
        }
        for to in ends[from].clone() {
            fewest[to] = fewest[to].min(fewest[from] + 1);
        }
    }
    let count = fewest[fewest.len() - 1];
    if count <= 1 || count == usize::MAX {
        return vec![text];
    }

    // Among the ways to make that many parts, the most even one that breaks at pauses. Every part
    // of such a way ends at a break reached in the fewest parts, so only those steps count.
    let even = units.len() as f64 / count as f64;
    let mut costs = vec![f64::INFINITY; breaks.len()];
    costs[0] = 0.0;
    let mut origins = vec![0usize; breaks.len()];
    for from in 0..breaks.len() {
        if costs[from] == f64::INFINITY {
            continue;
        }
        for to in ends[from].clone() {
            if fewest[to] != fewest[from] + 1 {
                continue;
            }
            let uneven = ((breaks[to] - breaks[from]) as f64 - even) / even;
            let cost = costs[from] + uneven * uneven + penalty(breaks[to], &units);
            if cost < costs[to] {
                costs[to] = cost;
                origins[to] = from;
            }
        }
    }
    let mut parts = Vec::new();
    let mut to = breaks.len() - 1;
    while to > 0 {
        let from = origins[to];
        let piece = String::from_utf16_lossy(&units[breaks[from]..breaks[to]]);
        parts.push(piece.trim().to_owned());
        to = from;
    }
    parts.reverse();
    parts.retain(|part| !part.is_empty());
    parts
}

/// Measures lines anywhere in a text at the same cost: a typesetter walks its text from the
/// beginning to suggest a break, so it is given a short stretch from near the line instead.
struct LineMeasure<'a> {
    units: &'a [u16],
    layout: &'a Layout,
    base: usize,
    length: usize,
    typesetter: Option<Typesetter>,
}

impl LineMeasure<'_> {
    const STRETCH: usize = 1_000;

    /// Where [`MAXIMUM_CAPTION_LINES`] lines that start at `start` end, in UTF-16 units.
    fn end(&mut self, start: usize) -> usize {
        if self.typesetter.is_none() || start < self.base || start >= self.base + Self::STRETCH / 2 {
            self.load(start, Self::STRETCH);
        }
        while let Some(typesetter) = &self.typesetter {
            let limit = self.base + self.length;
            let mut end = start;
            for _ in 0..MAXIMUM_CAPTION_LINES {
                if end < limit {
                    end += typesetter.line_length(end - self.base, self.layout.width).max(1);
                }
            }
            // A line that ends with the stretch may go on past it.
            if !(end >= limit && limit < self.units.len()) {
                return end.min(self.units.len());
            }
            self.load(start, 2 * self.length);
        }
        self.units.len()
    }

    fn load(&mut self, start: usize, wanted: usize) {
        self.base = start;
        self.length = wanted.min(self.units.len().saturating_sub(start));
        let stretch = String::from_utf16_lossy(&self.units[start..start + self.length]);
        self.typesetter = self.layout.typesetter(&stretch);
    }
}

/// What a part costs for ending at `index`: nothing at the end of a sentence (or of the text), a
/// little at another pause, more between any two words.
fn penalty(index: usize, units: &[u16]) -> f64 {
    if index >= units.len() {
        return 0.0;
    }
    let mut last = index.saturating_sub(1);
    while last > 0 && units[last] == 0x20 {
        last -= 1;
    }
    match char::from_u32(u32::from(units[last])) {
        Some('.' | '!' | '?' | '…' | '。' | '！' | '？') => 0.0,
        Some(',' | ';' | ':' | '、' | '，' | '；' | '：') => 0.05,
        _ => 0.25,
    }
}
