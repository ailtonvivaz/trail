//! A video's time map applied to what plays and exports it. Times are nanoseconds; the source
//! clock is the recording's, the output clock the edited movie's.

use trail_media_drawing::VideoCaption;
use trail_runtime::VideoTimeMap;

/// The source instant an output picture shows.
pub fn source_nanoseconds(map: &VideoTimeMap, output: u64) -> u64 {
    map.source_time(output.min(map.output_duration())).unwrap_or(output)
}

/// Where a source instant lands in the output; an instant that was removed lands at the join.
pub fn output_nanoseconds(map: &VideoTimeMap, source: u64) -> u64 {
    if let Some(output) = map.output_time(source.min(map.duration)) {
        return output;
    }
    map.edits.iter().rev().find(|edit| edit.source.start <= source).map_or(source, |edit| edit.output.start)
}

/// Captions on the output clock. A caption removed whole is dropped; one cut through keeps the
/// part that plays.
pub fn captions(map: &VideoTimeMap, captions: &[VideoCaption]) -> Vec<VideoCaption> {
    let mapped = |seconds: f64| output_nanoseconds(map, (seconds * 1e9).round().max(0.0) as u64) as f64 / 1e9;
    captions
        .iter()
        .filter_map(|caption| {
            let (start, end) = (mapped(caption.start), mapped(caption.end));
            (end > start).then(|| VideoCaption {
                text: caption.text.clone(),
                start,
                end,
                whole_end: caption.whole_end.map(mapped),
            })
        })
        .collect()
}
