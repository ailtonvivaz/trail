//! A recorded sound on the clock of an edited video.

use std::path::Path;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::VideoTimeMap;

use crate::native::{AudioFile, AudioFormat, AudioSample, read_sound};

const BIT_RATE: u32 = 128_000;
/// Frames encoded at a time.
const BLOCK: usize = 16_384;

/// Writes `sound`, whose first sample plays `start_nanoseconds` into the recording, to `file` as
/// `map` edits the video: it starts with the video and ends with it. What a removed stretch held is
/// left out, and one that plays faster is silent: both are silent stretches.
pub fn write_edited_sound(sound: &Path, start_nanoseconds: u64, map: &VideoTimeMap, file: &Path) -> TrailResult<()> {
    let (mut samples, mut channels, mut rate) = (Vec::new(), 0, 0);
    read_sound(sound, |chunk| {
        (channels, rate) = (chunk.channels, chunk.sample_rate);
        match chunk.samples {
            Some(chunk) => samples.extend(chunk),
            None => samples.resize(samples.len() + chunk.frames * chunk.channels, 0.0),
        }
        Ok(())
    })?;
    if channels == 0 || rate == 0 {
        return Err(TrailError::new(TrailErrorCode::Internal, "The video's sound is empty."));
    }
    let edited = edited(&samples, channels, rate, start_nanoseconds, map);
    write_sound(&edited, channels, rate, file)
}

/// Writes interleaved `samples` to `file` as recordings keep their sound.
pub fn write_sound(samples: &[f32], channels: usize, rate: u32, file: &Path) -> TrailResult<()> {
    let failed = |cause: String| {
        TrailError::new(TrailErrorCode::Internal, "The video's sound could not be written.").detail("cause", cause)
    };
    let format = AudioFormat::linear_pcm(rate, channels as u32).map_err(|error| failed(error.to_string()))?;
    let mut output =
        AudioFile::aac(file, &format, rate, channels as u32, BIT_RATE).map_err(|error| failed(error.to_string()))?;
    for (index, block) in samples.chunks(BLOCK * channels).enumerate() {
        let sample = AudioSample::pcm(&format, block, channels, (index * BLOCK) as u64, rate);
        sample.and_then(|sample| output.append(&sample)).map_err(|error| failed(error.to_string()))?;
    }
    output.mark_finished();
    let closed = output.closer().finish_writing();
    if closed.completed {
        return Ok(());
    }
    Err(failed(closed.error.map_or_else(|| closed.status.to_string(), |error| error.to_string())))
}

fn edited(samples: &[f32], channels: usize, rate: u32, start_nanoseconds: u64, map: &VideoTimeMap) -> Vec<f32> {
    let frame =
        |nanoseconds: u64| ((u128::from(nanoseconds) * u128::from(rate) + 500_000_000) / 1_000_000_000) as usize;
    let start = frame(start_nanoseconds);
    let mut result = Vec::with_capacity(frame(map.output_duration()) * channels);
    let mut play = |from: Option<u64>, output_end: u64| {
        // Lengths come from where each part ends, so rounding never adds up.
        let count = frame(output_end).saturating_sub(result.len() / channels);
        for index in 0..count {
            let at = from.and_then(|from| (frame(from) + index).checked_sub(start)).map(|frame| frame * channels);
            match at.and_then(|at| samples.get(at..at + channels)) {
                Some(sound) => result.extend_from_slice(sound),
                None => result.resize(result.len() + channels, 0.0),
            }
        }
    };
    let mut source = 0;
    for edit in &map.edits {
        play(Some(source), edit.output.start);
        play(None, edit.output.end);
        source = edit.source.end;
    }
    play(Some(source), map.output_duration());
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_removed_stretch_leaves_the_sound_after_it_in_step_with_the_picture() {
        // 10 frames a second: frame n holds n. The sound starts 200 ms into the video.
        let samples: Vec<f32> = (0..20).map(|value| value as f32).collect();
        let still = 500_000_000..1_500_000_000;
        let map = VideoTimeMap::new(2_000_000_000, std::slice::from_ref(&still), false);
        let edited = edited(&samples, 1, 10, 200_000_000, &map);
        assert_eq!(edited, [0.0, 0.0, 0.0, 1.0, 2.0, 13.0, 14.0, 15.0, 16.0, 17.0]);
    }

    #[test]
    fn a_stretch_that_plays_faster_is_silent_and_the_sound_ends_with_the_video() {
        let samples = vec![1.0; 60];
        let still = 500_000_000..1_300_000_000;
        let map = VideoTimeMap::new(2_000_000_000, std::slice::from_ref(&still), true);
        let edited = edited(&samples, 2, 10, 0, &map);
        assert_eq!(edited.len(), 2 * 14);
        assert_eq!((&edited[..10], &edited[10..14]), (&[1.0; 10][..], &[0.0; 4][..]));
        assert!(edited[14..].iter().all(|sample| *sample == 1.0));
    }
}
