//! The file source of a device's microphone.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use async_trait::async_trait;
use trail_android_tools::MicrophoneRenderer;
use trail_base::{OnDrop, TrailError, TrailErrorCode, TrailResult, this_host};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::MicrophoneSelection;

use crate::decode::{DecodeError, decode};
use crate::resample::{RATE, to_microphone_rate};

static LOG: Logger = Logger::new(Area::Media, "microphone");

/// Half a second of silence before the sound, in 16-bit samples: a recording begins with a pause
/// before a person speaks, and a speech recognizer needs a moment before it hears.
const LEAD_IN_BYTES: usize = RATE as usize / 2 * 2;

/// Plays files, on a computer whose system has no voices to speak with.
pub struct MicrophoneFiles;

#[async_trait]
impl MicrophoneRenderer for MicrophoneFiles {
    fn sources(&self) -> &'static [&'static str] {
        &["file"]
    }

    async fn render(&self, selection: &MicrophoneSelection) -> TrailResult<Vec<u8>> {
        let Some(path) = selection.path.as_ref().map(PathBuf::from) else {
            return Err(invalid("Provide an absolute path to an audio file on the host."));
        };
        let cancelled = Arc::new(AtomicBool::new(false));
        let flag = cancelled.clone();
        let abandoned = OnDrop::new(move || flag.store(true, Ordering::SeqCst));
        let prepared = tokio::task::spawn_blocking(move || prepare(&path, &cancelled)).await;
        abandoned.disarm();
        prepared.unwrap_or_else(|error| {
            LOG.debug("The microphone audio task ended without a result", &[("cause", LogValue::error(&error))]);
            Err(TrailError::new(TrailErrorCode::Internal, "The microphone audio could not be prepared."))
        })
    }
}

/// Headerless mono signed 16-bit PCM at 48 kHz, after the lead-in.
fn prepare(path: &Path, cancelled: &AtomicBool) -> TrailResult<Vec<u8>> {
    const UNREADABLE: &str = concat!("Choose a readable audio file on ", this_host!(), ".");
    if !path.is_file() {
        return Err(invalid(UNREADABLE));
    }
    let sound = decode(path, cancelled).map_err(|error| match error {
        DecodeError::TooLong => invalid("Choose audio up to 5 minutes long."),
        DecodeError::Cancelled => TrailError::new(TrailErrorCode::Cancelled, "The microphone change was cancelled."),
        DecodeError::Unreadable(cause) => {
            LOG.debug("Could not read audio file", &[("cause", LogValue::private(cause))]);
            invalid(UNREADABLE)
        }
    })?;
    if sound.samples.is_empty() {
        return Err(invalid("The microphone source contains no audio."));
    }
    let samples = to_microphone_rate(sound.samples, sound.rate);
    let mut pcm = vec![0; LEAD_IN_BYTES];
    pcm.reserve(samples.len() * 2);
    for sample in samples {
        pcm.extend_from_slice(&((sample * 32_767.0).round() as i16).to_le_bytes());
    }
    Ok(pcm)
}

fn invalid(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A WAV of `rate` with the same `value` in every sample of `channels`.
    fn wav(directory: &Path, rate: u32, channels: u16, frames: u32, value: i16) -> PathBuf {
        let path = directory.join(format!("{rate}-{channels}.wav"));
        let spec = hound::WavSpec {
            channels,
            sample_rate: rate,
            bits_per_sample: 16,
            sample_format: hound::SampleFormat::Int,
        };
        let mut writer = hound::WavWriter::create(&path, spec).unwrap();
        (0..frames * u32::from(channels)).for_each(|_| writer.write_sample(value).unwrap());
        writer.finalize().unwrap();
        path
    }

    fn sample(pcm: &[u8], index: usize) -> i16 {
        i16::from_le_bytes([pcm[index * 2], pcm[index * 2 + 1]])
    }

    #[test]
    fn a_file_plays_as_mono_at_the_microphones_rate_after_half_a_second() {
        let folder = tempfile::tempdir().unwrap();
        let pcm = prepare(&wav(folder.path(), 24_000, 2, 24_000, 8_000), &AtomicBool::new(false)).unwrap();
        assert_eq!(pcm.len(), LEAD_IN_BYTES + 48_000 * 2);
        assert_eq!((sample(&pcm, 0), sample(&pcm, 23_999)), (0, 0));
        assert!(sample(&pcm, 48_000).abs_diff(8_000) <= 1);
    }

    #[test]
    fn a_file_that_is_no_sound_too_long_or_empty_is_refused_and_a_cancelled_one_stops() {
        let folder = tempfile::tempdir().unwrap();
        let text = folder.path().join("notes.mp3");
        std::fs::write(&text, "not a sound").unwrap();
        let message = |path: &Path| prepare(path, &AtomicBool::new(false)).unwrap_err().message;
        let unreadable = format!("Choose a readable audio file on {}.", trail_base::THIS_HOST);
        assert_eq!(message(&text), unreadable);
        assert_eq!(message(folder.path()), unreadable);
        assert_eq!(message(&wav(folder.path(), 8_000, 1, 8_000 * 301, 0)), "Choose audio up to 5 minutes long.");
        assert_eq!(message(&wav(folder.path(), 8_000, 2, 0, 0)), "The microphone source contains no audio.");
        let cancelled = prepare(&wav(folder.path(), 16_000, 1, 40_000, 0), &AtomicBool::new(true)).unwrap_err();
        assert_eq!(cancelled.code, TrailErrorCode::Cancelled);
    }
}
