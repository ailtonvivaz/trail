//! File and speech sources deliver headerless, mono, signed 16-bit PCM at 48 kHz, the format both
//! the iOS Simulator's Trail Microphone and the Android Runner's virtual microphone play.

use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use trail_base::{OnDrop, TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use trail_tools::MicrophoneSelection;

use crate::LOG;
use crate::native::{DecodeError, decode_file, synthesize_speech};

pub struct MicrophoneAudio;

impl MicrophoneAudio {
    pub const SAMPLE_RATE: u32 = 48_000;
    pub(crate) const MAXIMUM_BYTES: usize = 5 * 60 * Self::SAMPLE_RATE as usize * 2;
    /// Half a second of silence before the audio.
    pub const LEAD_IN_BYTES: usize = Self::SAMPLE_RATE as usize / 2 * 2;

    /// Seconds of prepared audio.
    pub fn duration(pcm: &[u8]) -> f64 {
        (pcm.len() / 2) as f64 / f64::from(Self::SAMPLE_RATE)
    }

    /// The audio of a file or speech selection; empty for any other source (silence).
    ///
    /// The audio starts after half a second of silence: a recording begins with a pause before a
    /// person speaks, and a speech recognizer needs a moment before it hears. Audio that starts on
    /// its first sample, as a voice does, loses its first word.
    pub async fn prepare(selection: &MicrophoneSelection) -> TrailResult<Vec<u8>> {
        let audio = match selection.source.as_str() {
            "file" => {
                let Some(path) = &selection.path else {
                    return Err(invalid("Provide an absolute path to an audio file on the host."));
                };
                Self::file(path).await?
            }
            "speech" => {
                let Some(text) = &selection.text else { return Err(invalid("Enter the text to speak.")) };
                Self::speech(text, selection.voice.as_deref(), selection.language.as_deref()).await?
            }
            _ => return Ok(Vec::new()),
        };
        if audio.is_empty() {
            return Ok(audio);
        }
        let mut prepared = vec![0; Self::LEAD_IN_BYTES];
        prepared.extend_from_slice(&audio);
        Ok(prepared)
    }

    pub async fn file(path: &str) -> TrailResult<Vec<u8>> {
        let path = PathBuf::from(path);
        blocking(move |cancelled| {
            match std::fs::metadata(&path) {
                Ok(metadata) if metadata.is_file() => {}
                Ok(_) => return Err(invalid_file()),
                Err(error) => {
                    LOG.debug("Could not read audio file", &[("cause", LogValue::error(&error))]);
                    return Err(invalid_file());
                }
            }
            decode_file(&path, cancelled).map_err(|error| match error {
                DecodeError::Refused(error) => error,
                DecodeError::Cancelled => {
                    TrailError::new(TrailErrorCode::Cancelled, "The microphone change was cancelled.")
                }
                DecodeError::Unreadable(domain) => {
                    LOG.debug("Could not read audio file", &[("domain", LogValue::private(domain))]);
                    invalid_file()
                }
            })
        })
        .await
    }

    pub async fn speech(text: &str, voice: Option<&str>, language: Option<&str>) -> TrailResult<Vec<u8>> {
        if text.trim().is_empty() {
            return Err(invalid("Enter the text to speak."));
        }
        let (text, voice, language) = (text.to_owned(), voice.map(str::to_owned), language.map(str::to_owned));
        blocking(move |cancelled| synthesize_speech(&text, voice.as_deref(), language.as_deref(), cancelled)).await
    }
}

/// Runs `work` off the async threads and tells it to give up when the caller stops waiting.
async fn blocking<T: Send + 'static>(
    work: impl FnOnce(&AtomicBool) -> TrailResult<T> + Send + 'static,
) -> TrailResult<T> {
    let cancelled = Arc::new(AtomicBool::new(false));
    let flag = cancelled.clone();
    let abandoned = OnDrop::new(move || flag.store(true, Ordering::SeqCst));
    let result = tokio::task::spawn_blocking(move || work(&cancelled)).await;
    abandoned.disarm();
    result.unwrap_or_else(|error| {
        LOG.debug("The microphone audio task ended without a result", &[("cause", LogValue::error(&error))]);
        Err(TrailError::new(TrailErrorCode::Internal, "The microphone audio could not be prepared."))
    })
}

fn invalid(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message)
}

fn invalid_file() -> TrailError {
    invalid("Choose a readable audio file on the Mac.")
}
