#![cfg(target_os = "macos")]

use trail_base::{TrailError, TrailErrorCode};
use trail_ios_microphone::{MicrophoneAudio, MicrophonePcmRenderer, PcmBuffer, PcmFile};

fn invalid(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message)
}

#[tokio::test]
async fn a_mono_wav_preserves_its_first_and_last_samples_across_a_decode_boundary() {
    let folder = tempfile::tempdir().unwrap();
    let path = folder.path().join("audio.wav");
    let mut values = vec![0_i16; 4_097];
    values[0] = 8_192;
    values[4_096] = -8_192;
    PcmFile::write_wav(&path, &values).unwrap();

    let pcm = MicrophoneAudio::file(path.to_str().unwrap()).await.unwrap();

    let expected: Vec<u8> = values.iter().flat_map(|value| value.to_le_bytes()).collect();
    assert_eq!(pcm, expected);
}

#[tokio::test]
async fn a_missing_file_is_reported_as_invalid_input() {
    let folder = tempfile::tempdir().unwrap();
    let path = folder.path().join("missing");

    let error = MicrophoneAudio::file(path.to_str().unwrap()).await.unwrap_err();

    assert_eq!(error, invalid("Choose a readable audio file on the Mac."));
}

#[tokio::test]
async fn speech_with_only_whitespace_is_rejected_before_opening_the_synthesizer() {
    let error = MicrophoneAudio::speech(" \n ", None, None).await.unwrap_err();

    assert_eq!(error, invalid("Enter the text to speak."));
}

#[test]
fn resampling_24_khz_audio_produces_the_complete_48_khz_interval() {
    let input = PcmBuffer::float_mono(24_000.0, &[0.5; 2_400]).unwrap();
    let mut renderer = MicrophonePcmRenderer::default();
    renderer.append(&input).unwrap();

    let output = renderer.finish().unwrap();

    assert_eq!(output.len(), 4_800 * 2);
    let midpoint = i16::from_le_bytes([output[4_800], output[4_801]]);
    assert!((16_368..=16_400).contains(&midpoint), "{midpoint}");
}

#[test]
fn an_empty_source_cannot_start_injection() {
    let error = MicrophonePcmRenderer::default().finish().unwrap_err();

    assert_eq!(error, invalid("The microphone source contains no audio."));
}

#[tokio::test]
#[ignore = "live: renders speech with the Mac's synthesizer"]
async fn speech_renders_off_the_main_thread() {
    let pcm = MicrophoneAudio::speech("hello", None, Some("en-US")).await.unwrap();

    assert!(MicrophoneAudio::duration(&pcm) > 0.1);
}
