//! The samples of a subtitle track: a caption's text while it is said and an empty one between
//! captions, so none stays on screen past its end.

use trail_media_drawing::VideoCaption;

fn milliseconds(seconds: f64) -> i64 {
    (seconds * 1_000.0).round() as i64
}

/// The texts of the track in milliseconds, without gaps, so captions in a row share the instant
/// between them.
pub(crate) fn timeline(captions: &[VideoCaption], duration: f64) -> Vec<(String, i64, i64)> {
    let mut samples = Vec::new();
    let mut cursor = 0;
    for caption in captions {
        let start = milliseconds(caption.start).max(cursor);
        let end = milliseconds(caption.end);
        if end <= start {
            continue;
        }
        if start > cursor {
            samples.push((String::new(), cursor, start));
        }
        samples.push((caption.text.clone(), start, end));
        cursor = end;
    }
    let last = milliseconds(duration);
    if last > cursor {
        samples.push((String::new(), cursor, last));
    }
    samples
}
