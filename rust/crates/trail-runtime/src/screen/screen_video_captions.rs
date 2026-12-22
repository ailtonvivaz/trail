//! The captions of a video, from the speech its timeline kept.

use serde::{Deserialize, Serialize};
use unicode_segmentation::UnicodeSegmentation;

use super::{ScreenVideoEvent, ScreenVideoEventKind, ScreenVideoSpeech};
use crate::text::trimmed;

/// One caption of a video: what the screen reader said, from `start` to `end` nanoseconds of the
/// video.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenVideoCaption {
    pub text: String,
    pub start: u64,
    pub end: u64,
    /// When the voice would have said the whole text, when that is past `end`: the reader cut it
    /// short, or something else took its place. `None` when the whole text was said by `end`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub whole_end: Option<u64>,
}

/// The captions of a video, from the speech its timeline kept. One rule for every export.
///
/// - The phrases of one piece of feedback (the same `group`, said one after the other) are one
///   caption, joined with ", " as the reader's own caption panel shows them, or with a space after
///   one that already ends in a pause ("mais." and "Botão" are "mais. Botão").
/// - A caption runs from when the voice began it to when the voice stopped it. Where the device
///   does not tell the end, it runs until the next caption or for as long as the phrase takes to
///   say at the normal rate, whichever comes first.
/// - Captions never overlap (a subtitle track shows one at a time): one that would run into the
///   next ends where the next begins. Nothing runs past the video's end.
/// - A caption cut short also says when its whole text would have ended (`whole_end`), at the pace
///   the same voice kept in the longest phrase it said to its end, so what is drawn can follow the
///   voice and leave out what it never reached.
pub struct ScreenVideoCaptions;

/// Phrases the voice began at once, timed as one by the reader.
#[derive(Clone, Copy)]
struct Run {
    start: u64,
    end: Option<u64>,
    characters: u64,
    interrupted: Option<bool>,
}

struct Piece<'a> {
    text: String,
    group: Option<&'a str>,
    start: u64,
    end: Option<u64>,
    /// The phrases the voice began together, last: the reader times them as one.
    run: Run,
}

/// How long this video's voice takes per character, from the longest phrase it said to its end: a
/// short one is mostly the silence around it, which would make a long one seem slower than it is.
#[derive(Default)]
struct Pace {
    /// Characters and nanoseconds.
    longest: Option<(u64, u64)>,
}

impl Pace {
    fn add(&mut self, run: &Run) {
        if run.interrupted == Some(false)
            && let Some(end) = run.end
            && end > run.start
            && run.characters > self.longest.map_or(0, |l| l.0)
        {
            self.longest = Some((run.characters, end - run.start));
        }
    }

    /// The estimate of the normal rate when the voice said nothing to its end.
    fn length(&self, count: u64) -> u64 {
        match self.longest {
            Some((characters, nanoseconds)) => {
                (nanoseconds as f64 / characters as f64 * count as f64) as u64
            }
            None => count * ScreenVideoCaptions::ESTIMATED_NANOSECONDS_PER_CHARACTER,
        }
    }
}

const PAUSES: [&str; 14] = [
    ".", ",", ";", ":", "!", "?", "…", "。", "、", "，", "；", "：", "！", "？",
];

fn joined(text: &str, next: &str) -> String {
    let paused = text
        .graphemes(true)
        .next_back()
        .is_some_and(|last| PAUSES.contains(&last));
    if paused {
        format!("{text} {next}")
    } else {
        format!("{text}, {next}")
    }
}

impl ScreenVideoCaptions {
    /// How long the normal speech rate takes per character, for a phrase whose end the device does
    /// not tell (the pace Trail's Android speech engine keeps).
    pub const ESTIMATED_NANOSECONDS_PER_CHARACTER: u64 = 65_000_000;
    /// The shortest estimated caption, so a short word stays readable.
    pub const MINIMUM_ESTIMATED_NANOSECONDS: u64 = 1_000_000_000;

    fn estimated_end(start: u64, characters: u64) -> u64 {
        let estimate = Self::MINIMUM_ESTIMATED_NANOSECONDS
            .max(characters * Self::ESTIMATED_NANOSECONDS_PER_CHARACTER);
        start + estimate
    }

    pub fn captions(events: &[ScreenVideoEvent], duration: u64) -> Vec<ScreenVideoCaption> {
        let mut spoken: Vec<(u64, &ScreenVideoSpeech)> = events
            .iter()
            .filter(|e| e.kind == ScreenVideoEventKind::Speech)
            .filter_map(|e| e.speech.as_ref().map(|s| (e.t, s)))
            .collect();
        // Stable: phrases at the same instant keep the order they were said.
        spoken.sort_by_key(|(t, _)| *t);

        let mut pieces: Vec<Piece> = Vec::new();
        let mut pace = Pace::default();
        for (t, speech) in spoken {
            let text = trimmed(&speech.text);
            if text.is_empty() || t >= duration {
                continue;
            }
            let characters = text.graphemes(true).count() as u64;
            let run = Run {
                start: t,
                end: speech.end_t,
                characters,
                interrupted: speech.interrupted,
            };
            let group = speech.group.as_deref();
            match pieces.last_mut() {
                Some(last) if group.is_some() && last.group == group => {
                    last.text = joined(&last.text, text);
                    if let Some(end) = speech.end_t {
                        last.end = Some(last.end.unwrap_or(end).max(end));
                    }
                    if last.run.start == t {
                        last.run.characters += characters;
                    } else {
                        pace.add(&last.run);
                        last.run = run;
                    }
                }
                previous => {
                    if let Some(previous) = previous {
                        pace.add(&previous.run);
                    }
                    pieces.push(Piece {
                        text: text.to_owned(),
                        group,
                        start: t,
                        end: speech.end_t,
                        run,
                    });
                }
            }
        }
        if let Some(last) = pieces.last() {
            pace.add(&last.run);
        }

        let mut captions = Vec::new();
        for (index, piece) in pieces.iter().enumerate() {
            let next = pieces.get(index + 1).map(|p| p.start);
            // An end before the last phrase began is an earlier phrase's: the last one's was not
            // told.
            let told = piece
                .end
                .filter(|&end| end >= piece.run.start)
                .unwrap_or_else(|| Self::estimated_end(piece.run.start, piece.run.characters));
            let whole = if piece.run.interrupted == Some(true) {
                told.max(piece.run.start + pace.length(piece.run.characters))
            } else {
                told
            };
            let end = told.min(next.unwrap_or(told)).min(duration);
            if end <= piece.start {
                continue;
            }
            captions.push(ScreenVideoCaption {
                text: piece.text.clone(),
                start: piece.start,
                end,
                whole_end: (whole > end).then_some(whole),
            });
        }
        captions
    }
}
